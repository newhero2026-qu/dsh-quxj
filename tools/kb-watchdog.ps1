$ErrorActionPreference = "SilentlyContinue"
$log = "E:\dsh\tools\kb-watchdog.log"
# 2026-12-19：旧知识库停用。本脚本维护：新知识库网页服务（后台8767 + 带BasicAuth网关8765）、
# DSH Web 隧道（18766）和新知识库隧道（18765→8765）；不再维护旧 kb_web.py（8765 旧看板）。
# 2026-12-21：新增固定密码网关 dsh_web_gateway.py（8769，Basic Auth + 自签 owner Cookie），
# 18766 隧道改指 8769，手机网页直连不再需要 token。DSH Web 实际端口写进上游端口文件供网关读取。
$key = "E:\dsh\.ssh\ecs_ed25519"
$hostIp = "123.57.178.214"

function Log($msg) {
    $line = (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + " " + $msg
    Add-Content -LiteralPath $log -Value $line -Encoding UTF8
}

function Get-RoamPort {
    # 2026-12-16：18766 隧道指当前 DSH Web GUI 端口。
    # DSH 每次重启 web 端口会变，且监听可能在 desktop-host 子进程；
    # 遍历本机 40000-65000 的监听端口，用 HTTP 标题 "Connect to this Host" 识别。
    # 2026-12-18 修复：dsh-go 会另起一个旧 CLI web（55972 等），它用默认 Host 校验，
    # 公网 Host: web.quxj.net 过来会 403。所以要带 Host: web.quxj.net 探测，
    # 并且只认 DSH 桌面主进程（窗口进程）派生的监听端口 —— 那个才是实际在用、
    # trustedHosts 配了 web.quxj.net 的实例。
    try {
        $webHosts = @()
        $wv = $null
        try {
            $patch = Get-Content -LiteralPath 'E:\dsh\.dsh\profiles\desktop\cordis.patch.yml' -Raw -ErrorAction SilentlyContinue
            if ($patch -match 'publicUrl:\s*"https://([^"]+)"') { $wv = $Matches[1] }
            if ($patch -match 'trustedHosts:\s*\r?\n\s*-\s*([^\r\n]+)') { $webHosts += $Matches[1].Trim() }
            if ($wv -and ($webHosts -notcontains $wv)) { $webHosts += $wv }
        } catch { }
        if ($webHosts.Count -eq 0) { $webHosts = @('web.quxj.net') }
        $desktopPids = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue |
                         Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -ExpandProperty Id)
        $childPids = New-Object System.Collections.Generic.HashSet[int]
        if ($desktopPids.Count -gt 0) {
            $all = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
            foreach ($p in $all) { if ($desktopPids -contains [int]$p.ParentProcessId) { [void]$childPids.Add([int]$p.ProcessId) } }
        }
        $ports = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                 Where-Object { $_.LocalPort -ge 40000 -and $_.LocalPort -le 65000 -and $_.LocalAddress -eq '127.0.0.1' -and
                                ($childPids.Count -eq 0 -or $childPids.Contains([int]$_.OwningProcess)) } |
                 Select-Object -ExpandProperty LocalPort -Unique | Sort-Object
        foreach ($port in $ports) {
            $isTarget = $false
            foreach ($h in $webHosts) {
                try {
                    $response = Invoke-WebRequest -Uri ("http://127.0.0.1:" + $port + "/") -Headers @{ Host = $h } -UseBasicParsing -TimeoutSec 3 -ErrorAction SilentlyContinue
                    if ($response.StatusCode -in @(200,401,403) -and $response.Content -match 'Connect to this Host') { $isTarget = $true; break }
                } catch {
                    # 401 也会抛异常，但仍可从响应体里找标题
                    $body = $null; if ($_.Exception.Response) { $body = $_.Exception.Response.GetResponseStream() }
                    if ($body) {
                        $reader = New-Object System.IO.StreamReader($body)
                        $text = $reader.ReadToEnd()
                        if ($text -match 'Connect to this Host') { $isTarget = $true; break }
                    }
                }
            }
            if ($isTarget) { return [int]$port }
        }
        # 兜底：若按桌面进程过滤没找到（例如桌面主进程没窗口句柄），退回旧的全端口扫描
        $ports = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
                 Where-Object { $_.LocalPort -ge 40000 -and $_.LocalPort -le 65000 -and $_.LocalAddress -eq '127.0.0.1' } |
                 Select-Object -ExpandProperty LocalPort -Unique | Sort-Object
        foreach ($port in $ports) {
            try {
                $response = Invoke-WebRequest -Uri ("http://127.0.0.1:" + $port + "/") -Headers @{ Host = $webHosts[0] } -UseBasicParsing -TimeoutSec 3 -ErrorAction SilentlyContinue
                if ($response.StatusCode -in @(200,401,403) -and $response.Content -match 'Connect to this Host') {
                    return [int]$port
                }
            } catch {
                # 401 也会抛异常，但仍可从响应体里找标题
                $body = $null; if ($_.Exception.Response) { $body = $_.Exception.Response.GetResponseStream() }
                if ($body) {
                    $reader = New-Object System.IO.StreamReader($body)
                    $text = $reader.ReadToEnd()
                    if ($text -match 'Connect to this Host') { return [int]$port }
                }
            }
        }
    } catch { }
    return $null
}
$newKbPy = "E:\新知识库\新知识库源程序可复用\.venv\Scripts\python.exe"
$newKbWeb = "E:\dsh\tools\newkb_web.py"
$newKbGateway = "E:\dsh\tools\newkb_gateway.py"
$oldKbPy = "E:\runtimes\python312\python.exe"
if (-not (Test-Path -LiteralPath $oldKbPy)) { $oldKbPy = "D:\DeepSeek Harness\resources\runtime\primary-runtime\dependencies\python\python.exe" }
$oldKbDir = "E:\dsh\知识库"
$oldKbScript = "E:\dsh\知识库\_tools\kb_web.py"
$oldKbPort = 8768
$dshGwPy = "E:\runtimes\python312\python.exe"
if (-not (Test-Path -LiteralPath $dshGwPy)) { $dshGwPy = "D:\DeepSeek Harness\resources\runtime\primary-runtime\dependencies\python\python.exe" }
$dshGwScript = "E:\dsh\tools\dsh_web_gateway.py"
$dshGwPort = 8769
$upstreamFile = "E:\dsh\tools\dsh-web-upstream-port.txt"

function Test-PortListening([int]$port) {
    try { return [bool](Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue | Select-Object -First 1) } catch { return $false }
}

function Ensure-DshWebGateway {
    # 固定密码网关：手机端用固定密码登录，网关签发 owner Cookie 后反代到 DSH Web。
    if ((Test-Path -LiteralPath $dshGwScript) -and -not (Test-PortListening $dshGwPort)) {
        Log "dsh web gateway down, starting on $dshGwPort"
        Start-Process -FilePath $dshGwPy -ArgumentList @("-X", "utf8", $dshGwScript) -WorkingDirectory "E:\dsh\tools" -WindowStyle Hidden
        Start-Sleep -Seconds 2
    }
}

function Ensure-NewKbWeb {
    # 新知识库：无窗口后端 127.0.0.1:8767（只在跑时供外网/网关用；用户仍可开 exe 用 8766）
    if (Test-Path -LiteralPath $newKbPy) {
        if (-not (Test-PortListening 8767)) {
            Log "newkb backend down, starting on 8767"
            Start-Process -FilePath $newKbPy -ArgumentList @("-X", "utf8", $newKbWeb) -WorkingDirectory "E:\dsh\tools" -WindowStyle Hidden
            Start-Sleep -Seconds 2
        }
        if (-not (Test-PortListening 8765)) {
            Log "newkb gateway down, starting on 8765"
            Start-Process -FilePath $newKbPy -ArgumentList @("-X", "utf8", $newKbGateway) -WorkingDirectory "E:\dsh\tools" -WindowStyle Hidden
            Start-Sleep -Seconds 1
        }
    }
}

function Ensure-OldKb {
    # 旧知识库仅保留历史只读入口：旧看板 kb_web.py 跑在 127.0.0.1:8768；外部入口 https://123.57.178.214:8443（自签证书）
    if ((Test-Path -LiteralPath $oldKbScript) -and -not (Test-PortListening $oldKbPort)) {
        Log "oldkb board down, starting on 8768"
        Start-Process -FilePath $oldKbPy -ArgumentList @($oldKbScript, "--lan", "--port", "$oldKbPort", "--no-open") -WorkingDirectory $oldKbDir -WindowStyle Hidden
        Start-Sleep -Seconds 3
    }
}

function Ensure-Tunnel {
    $roam = Get-RoamPort
    if ($roam) { Set-Content -LiteralPath $upstreamFile -Value $roam -Encoding ASCII }
    $existing = @(Get-CimInstance Win32_Process -Filter "Name='ssh.exe'" | Where-Object { $_.CommandLine -like "*18766*" })
    # 18766 固定指向网关 8769；DSH Web 端口变化只改上游端口文件，不用重建隧道。
    $ok = $false
    foreach ($e in $existing) {
        if ($e.CommandLine -like "*127.0.0.1:18765:127.0.0.1:8765*" -and $e.CommandLine -like "*127.0.0.1:18764:127.0.0.1:8768*" -and $e.CommandLine -like ("*127.0.0.1:18766:127.0.0.1:" + $dshGwPort + "*")) { $ok = $true }
    }
    if ($ok) { return }
    Log ("tunnel restart, roamPort=" + $roam + ", gatewayPort=" + $dshGwPort + ", existingSsh=" + $existing.Count)
    foreach ($e in $existing) { Stop-Process -Id $e.ProcessId -Force -ErrorAction SilentlyContinue }
    $sshArgs = @("-i", $key, "-N", "-T", "-o", "StrictHostKeyChecking=no", "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3", "-o", "ExitOnForwardFailure=yes", "-R", "127.0.0.1:18765:127.0.0.1:8765", "-R", "127.0.0.1:18764:127.0.0.1:8768", "-R", ("127.0.0.1:18766:127.0.0.1:" + $dshGwPort), ("root@" + $hostIp))
    Start-Process -FilePath "C:\Windows\System32\OpenSSH\ssh.exe" -ArgumentList $sshArgs -WindowStyle Hidden
    Start-Sleep -Seconds 3
}

Log "watchdog started (newkb web/gateway + oldkb board + dsh fixed-password gateway + DSH web tunnel)"
$loop = 0
while ($true) {
    $loop++
    try { Ensure-NewKbWeb } catch { Log ("Ensure-NewKbWeb error: " + $_.Exception.Message) }
    try { Ensure-OldKb } catch { Log ("Ensure-OldKb error: " + $_.Exception.Message) }
    try { Ensure-DshWebGateway } catch { Log ("Ensure-DshWebGateway error: " + $_.Exception.Message) }
    try { Ensure-Tunnel } catch { Log ("Ensure-Tunnel error: " + $_.Exception.Message) }
    if (($loop % 20) -eq 0) { Log ("heartbeat, loop=" + $loop) }
    Start-Sleep -Seconds 30
}
