# dsh-quxj 配套工具

本目录是 DSH 0.3 手机远程连接的配套运维脚本（部署在 Windows 主机 `E:\dsh\tools\`）：

1. **固定密码网关（2026-12-21 起，唯一入口）**：`dsh_web_gateway.py` + `kb-watchdog.ps1` + `kb-keepalive.ps1`

> 原 B 方案「登录链接自动推送」（`dsh-login-link-push.mjs` / `.cmd`，Windows 计划任务 `DSH登录链接推送`）已于 2026-12-21 停用并删除，本仓库中对应脚本也同步移除；手机远程登录改由上面的固定密码网关承担。

---

## 一、固定密码网关 `dsh_web_gateway.py`

### 为什么需要

DSH 0.3 自带认证只有「启动 token + 签名 Cookie」，没有固定口令配置项（`connection` Config 只有 `trustedHosts` / `recovery` / `maxRequestBodyBytes`）。所以在 DSH Web 前面加一层网关：HTTP Basic Auth 校验固定密码，通过后用 DSH 本地已有的签名密钥自签 owner Cookie 交给浏览器，之后所有请求（含 WebSocket）由 DSH 自己认 Cookie。手机浏览器只需输一次密码，DSH 重启也不用重新拿 token。

### 链路

```
手机/浏览器 https://web.quxj.net
  → 阿里云 nginx 443（web.conf，proxy_pass 127.0.0.1:18766）
  → ssh -R 127.0.0.1:18766:127.0.0.1:8769
  → 本机 dsh_web_gateway.py（127.0.0.1:8769，Basic Auth + 自签 Cookie）
  → 127.0.0.1:<DSH Web 当前端口>（读 dsh-web-upstream-port.txt，由 watchdog 每 30 秒探测写入）
```

### 行为

- 未认证且无有效 `dsh-auth-*` Cookie → `401` + `WWW-Authenticate: Basic realm="DSH Web", charset="UTF-8"`（浏览器弹登录框）。
- Basic Auth 通过（PBKDF2-SHA256 校验）→ 下发 2 个 `Set-Cookie`（v1 Cookie，authority 为 `https://web.quxj.net` 和 `web.quxj.net`，30 天）+ 反代 DSH 页面。
- 已有有效 Cookie → 直接放行，不再要密码。
- 反代普通 HTTP（保留公网 Host 供 DSH `trustedHosts` 校验），并把 WebSocket `/api/remote.mux` 升级后双向透传字节。

### 依赖 / 配置（与部署主机路径绑定，换机需改脚本常量）

- **固定密码哈希**：复用 `E:\dsh\tools\newkb-gateway-auth.json`（字段 `username` / `salt` / `iterations` / `hash`，PBKDF2-SHA256，与新知识库网关同一个密码）。**密码明文不写入本仓库和任何文档。**
- **签名密钥**：`E:\dsh\.dsh\.credentials.yaml` 里 `client-connection/browser-session` 的 `secret`（只读取，不打印）。
- **上游端口文件**：`E:\dsh\tools\dsh-web-upstream-port.txt`（watchdog 写入当前 DSH Web 端口）。
- **运行**：`python -X utf8 E:\dsh\tools\dsh_web_gateway.py`（监听 `127.0.0.1:8769`）。

### 配套保活 `kb-watchdog.ps1` / `kb-keepalive.ps1`

- `kb-watchdog.ps1`：
  - `Ensure-DshWebGateway`：8769 未监听就拉起 `dsh_web_gateway.py`；
  - `Ensure-Tunnel`：探测当前 DSH Web 端口写入 `dsh-web-upstream-port.txt`，把 SSH 反向隧道 `18766` 固定指向网关 `8769`（DSH 重启只改端口文件，**不用重建隧道**）；
  - 同时维护新知识库后端(8767)/网关(8765)和旧知识库只读看板(8768)。
- `kb-keepalive.ps1`（Windows 计划任务 `DSH知识库保活`，每 5 分钟，RunLevel=Highest）：
  - 检查 watchdog / C 盘守卫是否在跑，不在就拉起；
  - 发现 `E:\dsh\tools\.restart-watchdog` 标记时，结束旧 watchdog、旧 ssh 隧道、旧看板、旧网关进程后重启。
- **改完 watchdog 后的重启方法**：写 `.restart-watchdog` 标记，然后 `schtasks /Run /TN "DSH知识库保活"`。必须由提权任务执行——watchdog 及其子进程是提权进程，普通会话的 `Stop-Process` 会报 `Access is denied`。

### 踩坑记录

- **WebSocket 代理不能只测握手 `101`**，必须验证升级后的数据帧透传。`_proxy_ws` 曾因 `client, socks = self.connection, [client, up]` 同行自引用抛 `UnboundLocalError`，异常处理又往已升级的连接写 HTTP 502 文本，结果页面能打开但一直「重新连接中」。修复：先拆 `head/rest` 再各发一次；先赋值 `client = self.connection` 再建 `socks`；加 `upgraded` 标记，升级后出错只关连接、不再写 HTTP 错误响应；上游非 101 的拒绝响应原样回传。
- 修复后验证方法：用能自解 WebSocket 帧的脚本对比三路（直连 DSH、本机网关 8769、公网 `wss://web.quxj.net/api/remote.mux`）——都应 `101` → 收到 DSH 的 ping（opcode 9）→ 发测试帧得到同样的 `invalid Remote stream request` 关闭帧。

对应踩坑细节见本机 `E:\dsh\基础设置\1设置-04-踩坑日志.md`（2026-12-21 的「固定密码网关」相关条目）。
