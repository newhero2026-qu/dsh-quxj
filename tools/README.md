# dsh-quxj 配套工具

## dsh-login-link-push.mjs / .cmd

DSH 重启后进程启动 token 会失效，手机远程连接需要新的登录链接。这个工具自动处理：

- 自签 owner cookie（读取 `$DSH_HOME/.credentials.yaml` 里 `client-connection/browser-session` 的 secret，不打印）
- 调用 `/api/remoteConnection/loginUrl` 拿长期登录链接（Host 重启前有效）
- 按 token 指纹去重，链接没变就不推（不刷屏）
- 变了就推送到微信（`wx_send_v2.mjs`）和邮箱（`sendmail.py`）

### 部署/使用

脚本本体依赖本机已安装的：
- Node：`D:\DeepSeek Harness\resources\runtime\primary-runtime\dependencies\node\bin\node.exe`
- 微信发送：`E:\dsh\tools\wx_send_v2.mjs`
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
