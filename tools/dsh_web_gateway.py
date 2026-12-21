# -*- coding: utf-8 -*-
"""DSH Web 固定密码网关（本机 127.0.0.1:8769 → 动态 DSH Web 端口）。

为什么需要：
  - DSH 0.3 的认证只有「启动 token + 签名 Cookie」，没有固定口令配置
    （connection Config 只有 trustedHosts / recovery / maxRequestBodyBytes；
     @deepseek-ai/dsh-host-authentication-token 也只有 cookieMaxAgeDays 等）。
  - 手机网页直连 https://web.quxj.net/ 若只用 token，DSH 每次重启 token 就变。
  - 本网关在 DSH 前面加一层 HTTP Basic Auth（密码固定，复用新知识库网关的
    newkb-gateway-auth.json，PBKDF2-SHA256 哈希），验证通过后用持久化的
    client-connection/browser-session secret 自签 owner Cookie 注入给浏览器。
    之后所有请求（含 WebSocket）由 DSH 自己认 Cookie，界面上不再出现 token。

链路：web.quxj.net:443 → nginx → ssh -R 18766 → 本网关 8769 → 127.0.0.1:<DSH Web 端口>
上游端口由 kb-watchdog.ps1 每 30 秒写进 dsh-web-upstream-port.txt，DSH 重启后自动跟上。

用法：
  python -X utf8 dsh_web_gateway.py            # 启动网关
"""
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import select
import socket
import sys
import threading
import time
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

LISTEN_HOST = "127.0.0.1"
LISTEN_PORT = 8769
UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT_FILE = Path(r"E:\dsh\tools\dsh-web-upstream-port.txt")
AUTH_FILE = Path(r"E:\dsh\tools\newkb-gateway-auth.json")
CRED_FILE = Path(r"E:\dsh\.dsh\.credentials.yaml")
AUTHORITIES = ("https://web.quxj.net", "web.quxj.net")
COOKIE_MAX_AGE = 30 * 24 * 3600
REALM = 'Basic realm="DSH Web", charset="UTF-8"'

try:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass


def b64u(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def b64u_decode(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def load_secret() -> bytes:
    text = CRED_FILE.read_text(encoding="utf-8")
    m = re.search(r"client-connection/browser-session:[\s\S]*?secret:\s*([A-Za-z0-9_-]+)", text)
    if not m:
        raise RuntimeError("凭据里找不到 client-connection/browser-session secret")
    return b64u_decode(m.group(1))


def cookie_name(authority: str) -> str:
    return "dsh-auth-" + b64u(hashlib.sha256(authority.encode("utf-8")).digest())


def sign_cookie(secret: bytes, authority: str) -> str:
    now = int(time.time() * 1000)
    payload = {
        "version": 1,
        "deviceKind": "browser",
        "nonce": b64u(secrets.token_bytes(16)),
        "authority": authority,
        "issuedAt": now,
        "expiresAt": now + COOKIE_MAX_AGE * 1000,
    }
    body = b64u(json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8"))
    sig = b64u(hmac.new(secret, body.encode("ascii"), hashlib.sha256).digest())
    return "%s=v1.%s.%s" % (cookie_name(authority), body, sig)


def issue_cookies(secret: bytes):
    return [sign_cookie(secret, a) for a in AUTHORITIES]


def valid_cookie(secret: bytes, value: str) -> bool:
    try:
        parts = value.split(".")
        if len(parts) != 3 or parts[0] != "v1":
            return False
        body, sig = parts[1], parts[2]
        want = b64u(hmac.new(secret, body.encode("ascii"), hashlib.sha256).digest())
        if not hmac.compare_digest(want, sig):
            return False
        payload = json.loads(b64u_decode(body).decode("utf-8"))
        return (payload.get("version") == 1
                and payload.get("authority") in AUTHORITIES
                and int(payload.get("expiresAt", 0)) > int(time.time() * 1000))
    except Exception:
        return False


def load_auth():
    try:
        return json.loads(AUTH_FILE.read_text(encoding="utf-8"))
    except Exception:
        return None


_upstream_cache = {"port": None, "at": 0.0}


def upstream_port():
    now = time.time()
    if _upstream_cache["port"] and now - _upstream_cache["at"] < 5:
        return _upstream_cache["port"]
    try:
        port = int(UPSTREAM_PORT_FILE.read_text(encoding="ascii").strip())
        if 1 <= port <= 65535:
            _upstream_cache["port"] = port
            _upstream_cache["at"] = now
            return port
    except Exception:
        pass
    return _upstream_cache["port"]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "DSH-Web-Gateway/1.0"
    daemon_threads = True

    def log_message(self, fmt, *args):
        return

    def _send(self, code, body=b"", ctype="text/html; charset=utf-8", extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.close_connection = True
        if self.command != "HEAD" and body:
            try:
                self.wfile.write(body)
            except Exception:
                pass

    def _unauthorized(self):
        body = ('<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">'
                '<title>DSH Web · 需要登录</title></head><body style="font-family:sans-serif;padding:40px">'
                '<h2>DSH Web</h2><p>此入口需要固定访问密码，请在浏览器弹出的登录框中输入。</p>'
                '</body></html>').encode("utf-8")
        self._send(401, body, extra={"WWW-Authenticate": REALM})

    def _bad_gateway(self, msg):
        self._send(502, ("DSH Web 暂时不可用：" + msg).encode("utf-8"), "text/plain; charset=utf-8")

    def _basic_ok(self) -> bool:
        cfg = load_auth()
        if not cfg:
            return False
        h = self.headers.get("Authorization", "")
        if not h.startswith("Basic "):
            return False
        try:
            raw = base64.b64decode(h[6:].strip()).decode("utf-8")
            user, pw = raw.split(":", 1)
        except Exception:
            return False
        if user != cfg.get("username"):
            return False
        try:
            got = hashlib.pbkdf2_hmac("sha256", pw.encode("utf-8"),
                                      bytes.fromhex(cfg["salt"]),
                                      int(cfg.get("iterations") or 200000)).hex()
            return hmac.compare_digest(got, cfg.get("hash", ""))
        except Exception:
            return False

    def _existing_cookie_ok(self, secret: bytes) -> bool:
        raw = self.headers.get("Cookie", "")
        for item in raw.split(";"):
            item = item.strip()
            if "=" not in item:
                continue
            name, value = item.split("=", 1)
            if name.startswith("dsh-auth-") and valid_cookie(secret, value):
                return True
        return False

    def _authorize(self):
        """返回 (放行?, 需要写入的 Set-Cookie 列表)。"""
        try:
            secret = load_secret()
        except Exception as e:
            self._bad_gateway("读取签名凭据失败：%s" % e)
            return None
        if self._existing_cookie_ok(secret):
            return []
        if self._basic_ok():
            return ["%s; Path=/; Max-Age=%d; Secure; SameSite=Lax" % (c, COOKIE_MAX_AGE)
                    for c in issue_cookies(secret)]
        self._unauthorized()
        return None

    def _forward_headers(self, set_cookies=None):
        hop = {"host", "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
               "te", "trailers", "transfer-encoding", "upgrade", "content-length",
               "accept-encoding", "authorization"}
        headers = {}
        for k, v in self.headers.items():
            if k.lower() in hop:
                continue
            headers[k] = v
        # DSH 用 Host 判 trustedHosts，保留公网原始 Host
        headers["Host"] = self.headers.get("Host", "web.quxj.net")
        headers["Accept-Encoding"] = "identity"
        if set_cookies:
            # 清掉浏览器可能残留的旧 dsh-auth-*，换成网关签发的
            old = [i.strip() for i in self.headers.get("Cookie", "").split(";")
                   if i.strip() and not i.strip().startswith("dsh-auth-")]
            parts = old + [c.split(";", 1)[0] for c in set_cookies]
            headers["Cookie"] = "; ".join(parts)
        return headers

    def _proxy_http(self, port, set_cookies):
        length = self.headers.get("Content-Length")
        body = None
        try:
            if length is not None and int(length) > 0:
                body = self.rfile.read(int(length))
        except Exception as e:
            self._send(400, ("读取请求失败: %s" % e).encode("utf-8"), "text/plain; charset=utf-8")
            return
        headers = self._forward_headers(set_cookies)
        if body is not None:
            headers["Content-Length"] = str(len(body))
        try:
            conn = HTTPConnection(UPSTREAM_HOST, port, timeout=300)
            conn.request(self.command, self.path, body=body, headers=headers)
            resp = conn.getresponse()
            data = resp.read()
            status, reason, rheaders = resp.status, resp.reason, resp.getheaders()
            conn.close()
        except Exception as e:
            self._bad_gateway(str(e))
            return
        self.send_response(status, reason)
        skip = {"connection", "keep-alive", "transfer-encoding", "content-length", "date", "server"}
        for k, v in rheaders:
            if k.lower() in skip:
                continue
            self.send_header(k, v)
        for c in (set_cookies or []):
            self.send_header("Set-Cookie", c)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        if data and self.command != "HEAD":
            try:
                self.wfile.write(data)
            except Exception:
                pass

    def _proxy_ws(self, port, set_cookies):
        """转发 WebSocket 升级，并双向透传字节。"""
        headers = self._forward_headers(set_cookies)
        lines = ["%s %s HTTP/1.1" % (self.command, self.path)]
        for k, v in headers.items():
            lines.append("%s: %s" % (k, v))
        lines += ["Upgrade: websocket", "Connection: Upgrade", "", ""]
        raw = "\r\n".join(lines).encode("latin-1")
        up = None
        upgraded = False
        try:
            up = socket.create_connection((UPSTREAM_HOST, port), timeout=10)
            up.sendall(raw)
            buf = b""
            while b"\r\n\r\n" not in buf:
                chunk = up.recv(4096)
                if not chunk:
                    break
                buf += chunk
            if not buf:
                self._bad_gateway("上游未响应 WebSocket 升级")
                return
            head, _, rest = buf.partition(b"\r\n\r\n")
            if b" 101 " not in head.split(b"\r\n", 1)[0]:
                # 上游拒绝升级（如 401/403）：把原始响应原样交回客户端
                self.connection.sendall(buf)
                self.close_connection = True
                return
            # 先发状态行与响应头，再把紧随其后的帧数据原样补发一次（不能重复发 buf）
            self.connection.sendall(head + b"\r\n\r\n")
            if rest:
                self.connection.sendall(rest)
            upgraded = True
            client = self.connection
            socks = [client, up]
            up.settimeout(None)
            client.settimeout(None)
            while True:
                readable, _, errored = select.select(socks, [], socks, 300)
                if errored:
                    break
                if not readable:
                    continue
                for s in readable:
                    try:
                        chunk = s.recv(65536)
                    except Exception:
                        chunk = b""
                    if not chunk:
                        socks.remove(s)
                        break
                    try:
                        (up if s is client else client).sendall(chunk)
                    except Exception:
                        socks.remove(s)
                        break
                if len(socks) < 2:
                    break
        except Exception as e:
            # 已升级的连接不能再写 HTTP 错误响应（会污染 WebSocket 帧流），直接关闭即可
            if not upgraded:
                try:
                    self._bad_gateway("WebSocket 转发失败：%s" % e)
                except Exception:
                    pass
        finally:
            if up is not None:
                try:
                    up.close()
                except Exception:
                    pass
        self.close_connection = True

    def _handle(self):
        set_cookies = self._authorize()
        if set_cookies is None:
            return
        port = upstream_port()
        if not port:
            self._bad_gateway("还没有探测到 DSH Web 端口，等保活脚本下一轮（约 30 秒）")
            return
        if self.headers.get("Upgrade", "").lower() == "websocket":
            self._proxy_ws(port, set_cookies)
        else:
            self._proxy_http(port, set_cookies)

    def do_GET(self): self._handle()
    def do_POST(self): self._handle()
    def do_PUT(self): self._handle()
    def do_PATCH(self): self._handle()
    def do_DELETE(self): self._handle()
    def do_HEAD(self): self._handle()
    def do_OPTIONS(self): self._handle()


def main():
    if not load_auth():
        print("缺少", AUTH_FILE, "，固定密码凭据不存在")
        return 2
    try:
        load_secret()
    except Exception as e:
        print("签名凭据不可用：", e)
        return 2
    srv = ThreadingHTTPServer((LISTEN_HOST, LISTEN_PORT), Handler)
    srv.daemon_threads = True
    print("dsh web gateway listening http://%s:%d -> DSH Web (Basic Auth, fixed password)" %
          (LISTEN_HOST, LISTEN_PORT), flush=True)
    srv.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
