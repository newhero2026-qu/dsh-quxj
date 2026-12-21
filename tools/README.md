# dsh-quxj 配套工具

本目录是 DSH 0.3 手机远程连接的配套运维脚本（部署在 Windows 主机 `E:\dsh\tools\`）。包含两部分：

1. **固定密码网关（主用，2026-12-21 起）**：`dsh_web_gateway.py` + `kb-watchdog.ps1` + `kb-keepalive.ps1`
2. **登录链接自动推送（备用兜底）**：`dsh-login-link-push.mjs` / `.cmd`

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

---

## 二、登录链接自动推送 `dsh-login-link-push.mjs` / `.cmd`（备用）

DSH 重启后进程启动 token 会失效，手机远程连接可用新的登录链接兜底。这个工具自动处理：

- 自签 owner cookie（读取 `$DSH_HOME/.credentials.yaml` 里 `client-connection/browser-session` 的 secret，不打印）
- 调用 `/api/remoteConnection/loginUrl` 拿长期登录链接（Host 重启前有效）
- 按 token 指纹去重，链接没变就不推（不刷屏）
- 变了就推送到微信（`wx_send_v2.mjs`）→ 失败转 QQ（`qq_direct_send.mjs`）→ 再发邮箱（`sendmail.py`），任一成功即记录状态

### 部署 / 使用

依赖本机已安装的：

- Node：`D:\DeepSeek Harness\resources\runtime\primary-runtime\dependencies\node\bin\node.exe`
- 微信发送：`E:\dsh\tools\wx_send_v2.mjs`
- QQ 兜底：`E:\dsh\tools\qq_direct_send.mjs`
- 邮箱发送：`E:\dsh\tools\mail\sendmail.py`（收件人 `qunewhero@qq.com`）
- 凭据：`E:\dsh\.dsh\.credentials.yaml`、`E:\dsh\.dsh\integrations\dsh-weixin\config.json`

实际部署路径是 `E:\dsh\tools\dsh-login-link-push.*`，通过 Windows 计划任务每 5 分钟运行一次（任务名 `DSH登录链接推送`）。挂在系统计划任务而非 DSH 自动化，DSH 重启不会杀掉它。

用法：

```powershell
node dsh-login-link-push.mjs --dry-run   # 只看链接，不推送
node dsh-login-link-push.mjs --force     # 强制推送（即使链接没变）
node dsh-login-link-push.mjs             # 正常运行（变化才推）
```

状态文件：`E:\dsh\.dsh\dsh-login-link-state.json`（记录上次推送的 token 指纹）。

> 安全提醒：登录链接含 owner 凭据，请勿转发；收到后及时登录。
