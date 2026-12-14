@echo off
chcp 65001 >nul
"D:\DeepSeek Harness\resources\runtime\primary-runtime\dependencies\node\bin\node.exe" "E:\dsh\tools\dsh-login-link-push.mjs" >> "E:\dsh\tools\dsh-login-link-push.log" 2>&1
