# DSH 网页隧道 / 环境保活（由 Windows 计划任务 DSH知识库保活 每 5 分钟调用）
# 2026-12-19：旧知识库（E:\dsh\知识库）及旧看板 8765 已停用，不再拉起 kb_web.py。
# 现在只保：kb-watchdog（它只维护 18766 → DSH Web 隧道）、C 盘守卫。
# 若存在标记 E:\dsh\tools\.restart-watchdog，会先结束旧 watchdog / 旧 ssh / kb_web.py，再重新拉起新 watchdog。
$ErrorActionPreference = 'SilentlyContinue'

$tools = 'E:\dsh\tools'
$log = Join-Path $tools 'kb-keepalive.log'
$mutexName = 'Local\KBKeepaliveTask'

function Write-Log([string]$msg) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ' + $msg
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
}

# 日志超过 1MB 轮转
try {
    if (Test-Path -LiteralPath $log) {
        if ((Get-Item -LiteralPath $log).Length -gt 1MB) {
            Move-Item -LiteralPath $log -Destination ($log + '.old') -Force
        }
    }
} catch { }

# 自锁：上一次还没跑完就跳过，避免叠加
$created = $false
$mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$created)
if (-not $created) { exit 0 }

$powershellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$wscriptExe = Join-Path $env:SystemRoot 'System32\wscript.exe'
$watchdog = Join-Path $tools 'kb-watchdog.ps1'
$guardLauncher = Join-Path $tools 'start-c-drive-guard.vbs'
$restartFlag = Join-Path $tools '.restart-watchdog'

# 一次性重启标记：改完 kb-watchdog.ps1 后放这个标记，本次计划任务会把旧 watchdog（可能还在跑旧代码）换掉。
if (Test-Path -LiteralPath $restartFlag) {
    Write-Log '检测到重启标记，结束旧 watchdog / 旧 ssh 隧道 / 旧 kb_web.py / 旧 DSH 固定密码网关并重启'
    Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'kb-watchdog\.ps1' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Get-CimInstance Win32_Process | Where-Object { $_.Name -eq 'ssh.exe' -and $_.CommandLine -match '18765|18766' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Get-CimInstance Win32_Process | Where-Object { $_.Name -like 'python*' -and $_.CommandLine -match 'kb_web\.py' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Get-CimInstance Win32_Process | Where-Object { $_.Name -like 'python*' -and $_.CommandLine -match 'dsh_web_gateway\.py' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
    Remove-Item -LiteralPath $restartFlag -Force
    Start-Sleep -Seconds 2
}

function Get-Snapshot {
    $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
    [pscustomobject]@{
        Watch  = @($all | Where-Object { $_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'kb-watchdog\.ps1' }).Count
        Guard  = @($all | Where-Object { $_.Name -eq 'powershell.exe' -and $_.CommandLine -match 'c-drive-guard\.ps1' }).Count
        Tunnel = @($all | Where-Object { $_.Name -eq 'ssh.exe' -and $_.CommandLine -match '18766' }).Count
    }
}

$acted = $false
$snap = Get-Snapshot

# 1) kb-watchdog 不在 -> 启动（它负责 DSH Web 隧道 18766）
if ($snap.Watch -eq 0) {
    Write-Log 'kb-watchdog 未运行，启动'
    Start-Process -FilePath $powershellExe -WindowStyle Hidden `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', $watchdog)
    $acted = $true
    Start-Sleep -Seconds 10
    $snap = Get-Snapshot
}

# 2) C 盘守卫不在 -> 启动
if ($snap.Guard -eq 0) {
    Write-Log 'c-drive-guard 未运行，启动'
    Start-Process -FilePath $wscriptExe -WindowStyle Hidden -ArgumentList ('"' + $guardLauncher + '"')
    $acted = $true
}

# 3) 结果核查（旧知识库 kb_web.py / 8765 已停用，不再检查/拉起）
if ($snap.Watch -eq 0) { Write-Log '警告：kb-watchdog 仍未运行，需人工查看' }
if ($snap.Tunnel -eq 0) { Write-Log '提示：SSH 隧道(18766 web.quxj.net)未运行，交给 kb-watchdog 的 Ensure-Tunnel 处理' }

# 4) 正常时每小时只留一条痕迹，避免日志膨胀
if (-not $acted) {
    if ((Get-Date).Minute -lt 5) {
        Write-Log ('正常 守护=' + $snap.Watch + ' 守卫=' + $snap.Guard + ' 隧道=' + $snap.Tunnel + '（旧知识库已停用）')
    }
} else {
    Write-Log ('处理完毕 守护=' + $snap.Watch + ' 守卫=' + $snap.Guard + ' 隧道=' + $snap.Tunnel)
}

try { $mutex.Dispose() } catch { }
exit 0
