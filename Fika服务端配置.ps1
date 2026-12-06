<#
.SYNOPSIS
    Fika 联机助手（樱花 FRP 双隧道）
.DESCRIPTION
    只做一件事：用樱花 FRP 的 TCP + UDP 两条隧道把 Fika 联机跑起来。
    会自动把公网地址与端口写入 fika.jsonc 和 Fika 客户端配置。
.PARAMETER SptPath
    SPT 根目录。默认自动向上查找。
.PARAMETER SelfTest
    只做环境自检后退出。
.PARAMETER Diagnose
    逐项诊断樱花 API / frpc / 配置读写。
#>
[CmdletBinding()]
param(
    [string]$SptPath,
    [switch]$SelfTest,
    [switch]$Diagnose,
    [switch]$InstallFika,
    [switch]$AutoOnline,
    [switch]$Watch,
    [switch]$HealthCheck
)

$ErrorActionPreference = 'Stop'
$script:FrpApiBase = 'https://api.natfrp.com/v4'
$script:ToolVersion = '4.4.1'

# ============================================================
# 路径
# ============================================================
function Resolve-SptPaths {
    param([string]$Hint)

    $candidates = @()
    if ($Hint) { $candidates += $Hint }
    if ($PSScriptRoot) { $candidates += $PSScriptRoot }
    try {
        $selfExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if ($selfExe) { $candidates += (Split-Path $selfExe -Parent) }
    }
    catch { }
    $candidates += (Get-Location).Path

    foreach ($start in $candidates) {
        if (-not (Test-Path -LiteralPath $start)) { continue }
        $dir = (Resolve-Path -LiteralPath $start).Path

        if (Test-Path -LiteralPath (Join-Path $dir 'SPT_Runtime\SPT.Server.exe')) {
            return [pscustomobject]@{ RootDir = $dir; RuntimeDir = (Join-Path $dir 'SPT_Runtime') }
        }
        if (Test-Path -LiteralPath (Join-Path $dir 'SPT.Server.exe')) {
            return [pscustomobject]@{ RootDir = (Split-Path $dir -Parent); RuntimeDir = $dir }
        }

        $cur = $dir
        while ($true) {
            if (Test-Path -LiteralPath (Join-Path $cur 'SPT_Runtime\SPT.Server.exe')) {
                return [pscustomobject]@{ RootDir = $cur; RuntimeDir = (Join-Path $cur 'SPT_Runtime') }
            }
            $parent = Split-Path $cur -Parent
            if (-not $parent -or $parent -eq $cur) { break }
            $cur = $parent
        }
    }
    return $null
}

# ============================================================
# 显示
# ============================================================
function Clear-Screen {
    try { Clear-Host } catch { }
}

function Write-Bar {
    param([string]$Text = '')
    Write-Host ('=' * 60) -ForegroundColor DarkCyan
    if ($Text) { Write-Host (' ' + $Text) -ForegroundColor Cyan }
}

function Write-Item {
    param([string]$Key, [string]$Text)
    Write-Host ('  [' + $Key + '] ') -ForegroundColor Yellow -NoNewline
    Write-Host $Text -ForegroundColor White
}

function Read-Choice {
    param([string]$Prompt = '请选择')
    Write-Host ''
    Write-Host ($Prompt + ' > ') -ForegroundColor Green -NoNewline
    $v = Read-Host
    if ($null -eq $v) { return '' }
    return ([string]$v).Trim()
}

function Read-Text {
    param([string]$Prompt)
    return ([string](Read-Host $Prompt)).Trim()
}

function Pause-Screen {
    Write-Host ''
    Write-Host '按回车键继续...' -ForegroundColor DarkGray -NoNewline
    [void](Read-Host)
}

function Confirm-Action {
    param([string]$Message)
    Write-Host ''
    Write-Host $Message -ForegroundColor Yellow
    $a = (Read-Text '  确认请输入 y').ToLower()
    return ($a -eq 'y' -or $a -eq 'yes')
}

function Write-ErrorLog {
    param($ErrorRecord)
    try {
        $logPath = Join-Path $script:ToolDir 'Fika联机助手.error.log'
        $line = '[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + $ErrorRecord.Exception.Message
        $line += "`r`n" + $ErrorRecord.ScriptStackTrace
        Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
        return $logPath
    }
    catch { return '' }
}

# ============================================================
# 文件读写
# ============================================================
function Get-SptHttpPath { return (Join-Path $script:RuntimeDir 'SPT_Data\configs\http.json') }
function Get-FikaServerConfigPath { return (Join-Path $script:RuntimeDir 'user\mods\fika-server\assets\configs\fika.jsonc') }
function Get-FikaClientCfgPath { return (Join-Path $script:RootDir 'BepInEx\config\com.fika.core.cfg') }

function Read-JsonFile {
    param([string]$Path)
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $clean = [regex]::Replace($raw, '(?m)^\s*//.*$', '')
    $clean = [regex]::Replace($clean, ',(\s*[}\]])', '$1')
    return ($clean | ConvertFrom-Json)
}

function Save-JsonFile {
    param([string]$Path, $Object)
    if (Test-Path -LiteralPath $Path) {
        Copy-Item -LiteralPath $Path -Destination ($Path + '.bak') -Force
    }
    $json = $Object | ConvertTo-Json -Depth 30
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-CfgFile {
    param([string]$Path)
    $lines = @(Get-Content -LiteralPath $Path -Encoding UTF8)
    $entries = @()
    $cat = 'General'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l -match '^\s*\[(.+?)\]\s*$') { $cat = $Matches[1].Trim(); continue }
        if ($l -match '^\s*[#;]') { continue }
        if ($l -match '^\s*([^=]+?)\s*=\s*(.*)$') {
            $entries += [pscustomobject]@{
                Index    = $i
                Category = $cat
                Key      = $Matches[1].Trim()
                Value    = $Matches[2].Trim()
            }
        }
    }
    return [pscustomobject]@{ Path = $Path; Entries = $entries }
}

function Get-CfgEntry {
    param([string]$Path, [string]$Category, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $f = Read-CfgFile -Path $Path
    return ($f.Entries | Where-Object { $_.Category -eq $Category -and $_.Key -eq $Key } | Select-Object -First 1)
}

function Set-CfgEntryValue {
    param([string]$Path, $Entry, [string]$NewValue)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $parts = [regex]::Split($raw, "(`r`n|`n)")
    $idx = $Entry.Index * 2
    if ($idx -ge $parts.Count) { throw '配置行索引越界，请重新读取。' }
    $parts[$idx] = ($Entry.Key + ' = ' + $NewValue)
    Copy-Item -LiteralPath $Path -Destination ($Path + '.bak') -Force
    [System.IO.File]::WriteAllText($Path, (-join $parts), (New-Object System.Text.UTF8Encoding($hasBom)))
}

function Set-FikaClientValue {
    param([string]$Key, [string]$Value)
    $path = Get-FikaClientCfgPath
    $e = Get-CfgEntry -Path $path -Category 'Network' -Key $Key
    if (-not $e) { return $false }
    Set-CfgEntryValue -Path $path -Entry $e -NewValue $Value
    return $true
}

# ============================================================
# 密钥
# ============================================================
function Protect-Secret {
    param([string]$Plain)
    try { Add-Type -AssemblyName System.Security -ErrorAction Stop } catch { }
    $b = [System.Text.Encoding]::UTF8.GetBytes($Plain)
    $e = [System.Security.Cryptography.ProtectedData]::Protect($b, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Convert]::ToBase64String($e)
}

function Unprotect-Secret {
    param([string]$Protected)
    try { Add-Type -AssemblyName System.Security -ErrorAction Stop } catch { }
    $b = [Convert]::FromBase64String($Protected)
    $d = [System.Security.Cryptography.ProtectedData]::Unprotect($b, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [System.Text.Encoding]::UTF8.GetString($d)
}

# ============================================================
# 樱花 API
# ============================================================
function Describe-FrpError {
    param([int]$Code, [string]$Message)
    switch ($Code) {
        401 { return '访问密钥无效或已过期，请到樱花面板重新复制。' }
        403 { return ('无权访问（' + $Message + '），可能需要实名认证。') }
        default {
            if ($Message) { return ($Message + '（代码 ' + $Code + '）') }
            return ('服务端返回错误代码 ' + $Code)
        }
    }
}

function Invoke-FrpApi {
    param([string]$Path, [string]$Token)

    if (-not $Token) { $Token = Get-FrpAccessKey }
    if (-not $Token) {
        return [pscustomobject]@{ Ok = $false; Data = $null; Message = '请先设置樱花访问密钥。' }
    }

    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

    $headers = @{ Authorization = ('Bearer ' + $Token); 'User-Agent' = 'FikaHelper' }
    $text = ''
    try {
        $resp = Invoke-WebRequest -Uri ($script:FrpApiBase + $Path) -Headers $headers -UseBasicParsing -TimeoutSec 30
        $text = [string]$resp.Content
    }
    catch {
        $response = $_.Exception.Response
        if ($response) {
            try {
                $sr = New-Object System.IO.StreamReader($response.GetResponseStream())
                $text = $sr.ReadToEnd()
                $sr.Close()
            }
            catch { }
        }
        if (-not $text) {
            return [pscustomobject]@{ Ok = $false; Data = $null; Message = ('请求失败：' + $_.Exception.Message) }
        }
    }

    $data = $null
    try { $data = $text | ConvertFrom-Json }
    catch { return [pscustomobject]@{ Ok = $false; Data = $null; Message = '返回内容不是有效 JSON。' } }

    if ($data -and ($data.PSObject.Properties.Name -contains 'code')) {
        $code = 0
        try { $code = [int]$data.code } catch { $code = -1 }
        if ($code -ne 0) {
            $msg = ''
            if ($data.PSObject.Properties.Name -contains 'msg') { $msg = [string]$data.msg }
            return [pscustomobject]@{ Ok = $false; Data = $null; Message = (Describe-FrpError -Code $code -Message $msg) }
        }
    }

    return [pscustomobject]@{ Ok = $true; Data = $data; Message = '' }
}

function Get-FrpTunnels {
    $r = Invoke-FrpApi -Path '/tunnels'
    if (-not $r.Ok) { return $r }

    $list = @()
    foreach ($t in @($r.Data)) {
        if ($null -eq $t) { continue }
        $list += [pscustomobject]@{
            Id        = [int]$t.id
            Name      = [string]$t.name
            Type      = ([string]$t.type).ToLower()
            NodeId    = [int]$t.node
            LocalIp   = [string]$t.local_ip
            LocalPort = [int]$t.local_port
            Remote    = [string]$t.remote
            Export    = [string]$t.export
            Online    = [bool]$t.online
        }
    }
    return [pscustomobject]@{ Ok = $true; Data = $list; Message = '' }
}

function Get-FrpNodes {
    $r = Invoke-FrpApi -Path '/nodes'
    if (-not $r.Ok) { return $r }

    $map = @{}
    if ($r.Data) {
        foreach ($p in $r.Data.PSObject.Properties) {
            $id = 0
            if (-not [int]::TryParse($p.Name, [ref]$id)) { continue }
            $nodeHost = ''
            if ($p.Value.PSObject.Properties.Name -contains 'host') { $nodeHost = [string]$p.Value.host }
            $map[$id] = $nodeHost
        }
    }
    return [pscustomobject]@{ Ok = $true; Data = $map; Message = '' }
}

function Get-RemoteAddress {
    param($Tunnel, $NodeMap)

    # 远程端口
    $remotePort = 0
    if ($Tunnel.Remote -match '(\d+)\s*$') { $remotePort = [int]$Matches[1] }

    # 远程主机：优先 export 里的第二段，其次节点域名
    $remoteHost = ''
    if ($Tunnel.Export) {
        $parts = $Tunnel.Export.Split('|')
        if ($parts.Count -ge 2 -and $parts[1]) { $remoteHost = $parts[1] }
    }
    if (-not $remoteHost -and $NodeMap -and $NodeMap.ContainsKey($Tunnel.NodeId)) {
        $remoteHost = $NodeMap[$Tunnel.NodeId]
    }

    # 域名解析为 IP：Fika 的 backendIp / 强制 IP 用 IP 更稳妥
    if ($remoteHost -and $remoteHost -notmatch '^\d{1,3}(\.\d{1,3}){3}$') {
        try {
            $ips = [System.Net.Dns]::GetHostAddresses($remoteHost) |
                Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork }
            if ($ips -and @($ips).Count -gt 0) {
                $remoteHost = @($ips)[0].IPAddressToString
            }
        }
        catch { }
    }

    return [pscustomobject]@{ Host = $remoteHost; Port = $remotePort }
}

# ============================================================
# frpc
# ============================================================
function Get-FrpDir { return (Join-Path $script:ToolDir 'FikaFrp') }
function Get-FrpConfigPath { return (Join-Path (Get-FrpDir) 'frp.json') }
function Get-FrpExePath { return (Join-Path (Get-FrpDir) 'frpc.exe') }
function Get-FrpLogPath { return (Join-Path (Get-FrpDir) 'frpc.log') }
function Get-FrpErrPath { return (Join-Path (Get-FrpDir) 'frpc.err.log') }

function Read-FrpConfig {
    $p = Get-FrpConfigPath
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Read-JsonFile -Path $p) } catch { return $null }
}

function Save-FrpConfig {
    param($Config)
    $dir = Get-FrpDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Save-JsonFile -Path (Get-FrpConfigPath) -Object $Config
}

function Get-FrpAccessKey {
    $cfg = Read-FrpConfig
    if (-not $cfg -or -not $cfg.AccessKeyProtected) { return $null }
    try { return (Unprotect-Secret -Protected $cfg.AccessKeyProtected) } catch { return $null }
}

function Get-FrpProcesses {
    $exe = Get-FrpExePath
    $list = @()
    foreach ($p in (Get-Process -Name 'frpc' -ErrorAction SilentlyContinue)) {
        $path = ''
        try { $path = $p.Path } catch { }
        if ($path -eq $exe) { $list += [pscustomobject]@{ Id = $p.Id } }
    }
    return $list
}

function Ensure-FrpcExe {
    param([switch]$Force)

    $dir = Get-FrpDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $exe = Get-FrpExePath

    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

    $manifest = $null
    try {
        $resp = Invoke-WebRequest -Uri ($script:FrpApiBase + '/system/clients') -UseBasicParsing -TimeoutSec 30 -Headers @{ 'User-Agent' = 'FikaHelper' }
        $manifest = [string]$resp.Content | ConvertFrom-Json
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = ('获取 frpc 下载信息失败：' + $_.Exception.Message) }
    }

    $url = ''; $hash = ''; $size = 0
    $category = $null
    foreach ($p in $manifest.PSObject.Properties) {
        if ($p.Name -match 'frpc') { $category = $p.Value; break }
    }
    if ($category -and $category.PSObject.Properties.Name -contains 'archs') {
        foreach ($a in $category.archs.PSObject.Properties) {
            if ($a.Name -notmatch 'windows' -or $a.Name -notmatch 'amd64') { continue }
            if ($a.Value.PSObject.Properties.Name -contains 'url') { $url = [string]$a.Value.url }
            if ($a.Value.PSObject.Properties.Name -contains 'hash') { $hash = [string]$a.Value.hash }
            if ($a.Value.PSObject.Properties.Name -contains 'size') { $size = [long]$a.Value.size }
            break
        }
    }
    if (-not $url) { return [pscustomobject]@{ Ok = $false; Message = '官方接口没有 Windows amd64 版 frpc。' } }

    if (-not $Force -and (Test-Path -LiteralPath $exe)) {
        $ok = $true
        if ($size -gt 0 -and (Get-Item -LiteralPath $exe).Length -ne $size) { $ok = $false }
        if ($ok -and $hash) {
            $actual = (Get-FileHash -LiteralPath $exe -Algorithm MD5).Hash.ToLower()
            if ($actual -ne $hash.ToLower()) { $ok = $false }
        }
        if ($ok) { return [pscustomobject]@{ Ok = $true; Message = 'frpc 已就绪。' } }
    }

    Write-Host ('  正在下载 frpc（约 ' + [math]::Round($size / 1MB, 1) + ' MB）...') -ForegroundColor DarkGray
    try {
        $bytes = (Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 300 -Headers @{ 'User-Agent' = 'FikaHelper' }).Content
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = ('下载 frpc 失败：' + $_.Exception.Message) }
    }
    if ($bytes -is [string]) { $bytes = [System.Text.Encoding]::GetEncoding(28591).GetBytes($bytes) }
    if (-not $bytes -or $bytes.Length -eq 0) { return [pscustomobject]@{ Ok = $false; Message = '下载到的 frpc 是空文件。' } }

    $tmp = $exe + '.tmp'
    [System.IO.File]::WriteAllBytes($tmp, $bytes)
    if ($hash) {
        $actual = (Get-FileHash -LiteralPath $tmp -Algorithm MD5).Hash.ToLower()
        if ($actual -ne $hash.ToLower()) {
            Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
            return [pscustomobject]@{ Ok = $false; Message = ('frpc 校验失败：期望 ' + $hash + '，实际 ' + $actual) }
        }
    }
    Move-Item -LiteralPath $tmp -Destination $exe -Force
    return [pscustomobject]@{ Ok = $true; Message = 'frpc 下载完成并通过校验。' }
}

function Start-FrpTunnels {
    param([int[]]$TunnelIds)

    if (-not $TunnelIds -or $TunnelIds.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Message = '隧道 ID 为空。' }
    }
    $running = @(Get-FrpProcesses)
    if ($running.Count -gt 0) {
        return [pscustomobject]@{ Ok = $false; Message = ('穿透已在运行（PID ' + $running[0].Id + '）。' ) }
    }
    $exe = Get-FrpExePath
    if (-not (Test-Path -LiteralPath $exe)) {
        return [pscustomobject]@{ Ok = $false; Message = 'frpc 尚未下载。' }
    }
    $token = Get-FrpAccessKey
    if (-not $token) {
        return [pscustomobject]@{ Ok = $false; Message = '访问密钥无效，请重新设置。' }
    }

    $log = Get-FrpLogPath
    $err = Get-FrpErrPath
    Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $err -ErrorAction SilentlyContinue

    $idText = ($TunnelIds -join ',')
    try {
        $proc = Start-Process -FilePath $exe `
            -ArgumentList @('-f', ($token + ':' + $idText), '-n') `
            -WorkingDirectory (Get-FrpDir) `
            -RedirectStandardOutput $log -RedirectStandardError $err `
            -WindowStyle Hidden -PassThru
        Start-Sleep -Seconds 4
        if (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) {
            return [pscustomobject]@{ Ok = $true; Message = ('frpc 已启动（PID ' + $proc.Id + '），隧道 ' + $idText); Pid = $proc.Id }
        }
        return [pscustomobject]@{ Ok = $false; Message = 'frpc 已退出，通常是密钥或隧道状态有误。' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = ('启动失败：' + $_.Exception.Message) }
    }
}

function Stop-FrpTunnels {
    $list = @(Get-FrpProcesses)
    if ($list.Count -eq 0) { return [pscustomobject]@{ Ok = $true; Message = '穿透未在运行。' } }
    foreach ($p in $list) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    return [pscustomobject]@{ Ok = $true; Message = ('已停止 ' + $list.Count + ' 个 frpc 进程。') }
}

function Start-SptServerProcess {
    $exe = Join-Path $script:RuntimeDir 'SPT.Server.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        return [pscustomobject]@{ Ok = $false; Message = ('找不到 SPT.Server.exe：' + $exe) }
    }
    if (Get-Process -Name 'SPT.Server' -ErrorAction SilentlyContinue) {
        return [pscustomobject]@{ Ok = $true; Message = 'SPT 服务端已在运行，跳过启动。' }
    }
    try {
        # 用 cmd start 拉起，并以最小化方式启动，避免服务器窗口抢走键盘焦点导致本界面按回车无响应
        $argLine = '/c start "SPT Server" /min /D "' + $script:RuntimeDir + '" "' + $exe + '"'
        Start-Process -FilePath 'cmd.exe' -ArgumentList $argLine -WindowStyle Hidden
        Start-Sleep -Seconds 2
        return [pscustomobject]@{ Ok = $true; Message = 'SPT 服务端已启动（最小化窗口，可在任务栏还原查看日志）。' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = ('启动服务端失败：' + $_.Exception.Message) }
    }
}

function Start-SptLauncher {
    $exe = Join-Path $script:RuntimeDir 'SPT.Launcher.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        return [pscustomobject]@{ Ok = $false; Message = ('找不到 SPT.Launcher.exe：' + $exe) }
    }
    if (Get-Process -Name 'SPT.Launcher' -ErrorAction SilentlyContinue) {
        return [pscustomobject]@{ Ok = $true; Message = 'SPT 启动器已在运行。' }
    }
    try {
        Start-Process -FilePath $exe -WorkingDirectory $script:RuntimeDir
        Start-Sleep -Seconds 1
        return [pscustomobject]@{ Ok = $true; Message = 'SPT 启动器已启动，请在启动器里登录并选择服务器。' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = ('启动启动器失败：' + $_.Exception.Message) }
    }
}

function Stop-SptServerProcess {
    $list = @(Get-Process -Name 'SPT.Server' -ErrorAction SilentlyContinue)
    if ($list.Count -eq 0) {
        return [pscustomobject]@{ Ok = $true; Message = '服务端未在运行。' }
    }
    $count = 0
    foreach ($p in $list) {
        try {
            Stop-Process -Id $p.Id -Force -ErrorAction Stop
            $count++
        }
        catch { }
    }
    Start-Sleep -Seconds 1
    return [pscustomobject]@{ Ok = $true; Message = ('已关闭 ' + $count + ' 个 SPT 服务端进程。') }
}

function Show-FrpLogTail {
    param([int]$Lines = 20)
    $shown = $false
    if (Test-Path -LiteralPath (Get-FrpLogPath)) {
        $c = @(Get-Content -LiteralPath (Get-FrpLogPath) -Tail $Lines -Encoding UTF8 -ErrorAction SilentlyContinue)
        if ($c.Count -gt 0) {
            Write-Host '  --- frpc 输出 ---' -ForegroundColor DarkCyan
            foreach ($l in $c) { Write-Host ('    ' + $l) -ForegroundColor Gray }
            $shown = $true
        }
    }
    if (Test-Path -LiteralPath (Get-FrpErrPath)) {
        $c = @(Get-Content -LiteralPath (Get-FrpErrPath) -Tail $Lines -Encoding UTF8 -ErrorAction SilentlyContinue)
        if ($c.Count -gt 0) {
            Write-Host '  --- 错误输出 ---' -ForegroundColor DarkCyan
            foreach ($l in $c) { Write-Host ('    ' + $l) -ForegroundColor DarkYellow }
            $shown = $true
        }
    }
    if (-not $shown) { Write-Host '  （暂无日志）' -ForegroundColor DarkGray }
}

# ============================================================
# 配置同步
# ============================================================
function Sync-FikaServerConfig {
    param([string]$RemoteHost, [int]$TcpPort)

    $path = Get-FikaServerConfigPath
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Message = '找不到 fika.jsonc：' + $path }
    }

    $cfg = Read-JsonFile -Path $path
    $cfg.server.SPT.http.port = $TcpPort
    $cfg.server.SPT.http.backendIp = $RemoteHost
    $cfg.server.SPT.http.backendPort = $TcpPort
    Save-JsonFile -Path $path -Object $cfg

    return [pscustomobject]@{
        Ok      = $true
        Message = ('fika.jsonc 已更新：port=' + $TcpPort + '，backendIp=' + $RemoteHost + '，backendPort=' + $TcpPort)
    }
}

function Sync-FikaClientConfig {
    param([string]$RemoteHost, [int]$UdpPort)

    $path = Get-FikaClientCfgPath
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Ok = $false; Message = '找不到 com.fika.core.cfg，请先启动一次游戏。' }
    }

    $ok1 = Set-FikaClientValue -Key 'Force IP' -Value $RemoteHost
    $ok2 = Set-FikaClientValue -Key 'UDP Port' -Value ([string]$UdpPort)
    $ok3 = Set-FikaClientValue -Key 'Use NAT Punching' -Value 'false'
    $ok4 = Set-FikaClientValue -Key 'Use Fika NAT Punch Server' -Value 'false'
    $ok5 = Set-FikaClientValue -Key 'Use Port Mapping' -Value 'false'

    if ($ok1 -and $ok2 -and $ok3 -and $ok4 -and $ok5) {
        return [pscustomobject]@{
            Ok      = $true
            Message = ('Fika 客户端已更新：强制IP=' + $RemoteHost + '，UDP端口=' + $UdpPort + '，NAT穿透已关闭')
        }
    }
    return [pscustomobject]@{ Ok = $false; Message = '部分客户端设置写入失败，可能配置文件被游戏占用。' }
}

# ============================================================
# 隧道选择
# ============================================================
function Select-Tunnel {
    param($Tunnels, [string]$Type, [string]$Label)

    $list = @($Tunnels | Where-Object { $_.Type -eq $Type })
    if ($list.Count -eq 0) { return $null }
    if ($list.Count -eq 1) { return $list[0] }

    Write-Host ''
    Write-Host ('  发现 ' + $list.Count + ' 条 ' + $Type.ToUpper() + ' 隧道，请选择用于' + $Label + '：') -ForegroundColor DarkCyan
    $i = 1
    foreach ($t in $list) {
        Write-Host ('  [{0}] {1}  本地 {2} -> 远程 {3}' -f $i, $t.Name, $t.LocalPort, $t.Remote) -ForegroundColor White
        $i++
    }
    $v = Read-Choice '输入序号'
    $idx = 0
    if ([int]::TryParse($v, [ref]$idx) -and $idx -ge 1 -and $idx -le $list.Count) {
        return $list[$idx - 1]
    }
    return $null
}

# ============================================================
# 一键联机
# ============================================================
function Invoke-Online {
    Clear-Screen
    Write-Bar '一键联机'

    if (-not (Get-FrpAccessKey)) {
        Write-Host '  还没有设置访问密钥。' -ForegroundColor Yellow
        Write-Host '  请先执行「设置访问密钥」。' -ForegroundColor DarkGray
        Pause-Screen
        return
    }

    Write-Host '  正在读取樱花隧道...' -ForegroundColor DarkGray
    $tr = Get-FrpTunnels
    if (-not $tr.Ok) {
        Write-Host ('  读取失败：' + $tr.Message) -ForegroundColor Red
        Pause-Screen; return
    }
    $tunnels = @($tr.Data)
    if ($tunnels.Count -eq 0) {
        Write-Host '  账号下没有隧道，请先在樱花面板创建 TCP 和 UDP 各一条。' -ForegroundColor Yellow
        Pause-Screen; return
    }

    $nr = Get-FrpNodes
    $nodeMap = @{}
    if ($nr.Ok) { $nodeMap = $nr.Data }

    $tcp = Select-Tunnel -Tunnels $tunnels -Type 'tcp' -Label '服务器登录（TCP）'
    if (-not $tcp) { Write-Host '  没有可用的 TCP 隧道。' -ForegroundColor Red; Pause-Screen; return }

    $udp = Select-Tunnel -Tunnels $tunnels -Type 'udp' -Label '游戏数据（UDP）'
    if (-not $udp) { Write-Host '  没有可用的 UDP 隧道。' -ForegroundColor Red; Pause-Screen; return }

    $tcpAddr = Get-RemoteAddress -Tunnel $tcp -NodeMap $nodeMap
    $udpAddr = Get-RemoteAddress -Tunnel $udp -NodeMap $nodeMap

    if (-not $tcpAddr.Host -or $tcpAddr.Port -le 0) {
        Write-Host '  无法解析 TCP 隧道的公网地址。' -ForegroundColor Red
        Pause-Screen; return
    }
    if (-not $udpAddr.Host -or $udpAddr.Port -le 0) {
        Write-Host '  无法解析 UDP 隧道的公网地址。' -ForegroundColor Red
        Pause-Screen; return
    }

    # 端口一致性检查：本地端口必须等于远程端口，否则转发链对不上
    $warn = @()
    if ($tcp.LocalPort -ne $tcpAddr.Port) {
        $warn += ('TCP 隧道本地端口 ' + $tcp.LocalPort + ' 与远程端口 ' + $tcpAddr.Port + ' 不一致')
    }
    if ($udp.LocalPort -ne $udpAddr.Port) {
        $warn += ('UDP 隧道本地端口 ' + $udp.LocalPort + ' 与远程端口 ' + $udpAddr.Port + ' 不一致')
    }

    Clear-Screen
    Write-Bar '确认联机参数'
    Write-Host ('  公网地址     : ' + $tcpAddr.Host) -ForegroundColor White
    Write-Host ('  服务器端口   : ' + $tcpAddr.Port + '（TCP ' + $tcp.Name + '）') -ForegroundColor White
    Write-Host ('  游戏 UDP 端口: ' + $udpAddr.Port + '（UDP ' + $udp.Name + '）') -ForegroundColor White
    Write-Host ''
    Write-Host '  将自动修改：' -ForegroundColor DarkCyan
    Write-Host ('    fika.jsonc  port / backendIp / backendPort') -ForegroundColor Gray
    Write-Host ('    Fika 客户端 强制 IP / UDP 端口') -ForegroundColor Gray

    if ($warn.Count -gt 0) {
        Write-Host ''
        foreach ($w in $warn) { Write-Host ('  [警告] ' + $w) -ForegroundColor Yellow }
        Write-Host '  请先到樱花面板把隧道本地端口改成与远程端口一致，否则队友连不上。' -ForegroundColor Yellow
        if (-not (Confirm-Action '仍然继续吗？')) { return }
    }

    if (-not (Confirm-Action '确认执行？')) { return }

    Write-Host ''
    Write-Host '  正在备份当前存档与配置...' -ForegroundColor DarkGray
    $bk = New-Backup -Reason '一键联机前自动备份'
    if ($bk.Ok) { Write-Host ('  [备份] ' + $bk.Message) -ForegroundColor DarkGray }
    else { Write-Host ('  [提示] ' + $bk.Message) -ForegroundColor DarkYellow }

    Write-Host ''
    $s1 = Sync-FikaServerConfig -RemoteHost $tcpAddr.Host -TcpPort $tcpAddr.Port
    if ($s1.Ok) { Write-Host ('  [OK] ' + $s1.Message) -ForegroundColor Green }
    else { Write-Host ('  [失败] ' + $s1.Message) -ForegroundColor Red }

    $s2 = Sync-FikaClientConfig -RemoteHost $udpAddr.Host -UdpPort $udpAddr.Port
    if ($s2.Ok) { Write-Host ('  [OK] ' + $s2.Message) -ForegroundColor Green }
    else { Write-Host ('  [失败] ' + $s2.Message) -ForegroundColor Red }

    if (-not $s1.Ok -or -not $s2.Ok) {
        Pause-Screen; return
    }

    Write-Host ''
    Write-Host '  正在准备 frpc...' -ForegroundColor DarkGray
    $fr = Ensure-FrpcExe
    if (-not $fr.Ok) {
        Write-Host ('  [失败] ' + $fr.Message) -ForegroundColor Red
        Pause-Screen; return
    }

    Write-Host '  正在启动穿透（TCP + UDP 同时）...' -ForegroundColor DarkGray
    $start = Start-FrpTunnels -TunnelIds @($tcp.Id, $udp.Id)
    if ($start.Ok) { Write-Host ('  [OK] ' + $start.Message) -ForegroundColor Green }
    else { Write-Host ('  [失败] ' + $start.Message) -ForegroundColor Red }

    if ($start.Ok) {
        try {
            Save-AutoStartConfig -TunnelIds @($tcp.Id, $udp.Id) -TcpPort $tcpAddr.Port -UdpPort $udpAddr.Port -HostName $tcpAddr.Host
            Write-Host '  [记录] 已保存隧道信息，可用于守护 / 开机自启。' -ForegroundColor DarkGray
        }
        catch { Write-Host ('  [提示] 保存隧道信息失败：' + $_.Exception.Message) -ForegroundColor DarkYellow }
    }

    Write-Host ''
    Show-FrpLogTail -Lines 15

    Write-Host ''
    Write-Host '  正在启动 SPT 服务端...' -ForegroundColor DarkGray
    $srv = Start-SptServerProcess
    if ($srv.Ok) { Write-Host ('  [OK] ' + $srv.Message) -ForegroundColor Green }
    else { Write-Host ('  [失败] ' + $srv.Message) -ForegroundColor Red }

    Write-Host ''
    Write-Bar '联机信息（发给队友）'
    Write-Host ('  服务器地址 : ' + $tcpAddr.Host + ':' + $tcpAddr.Port) -ForegroundColor Green
    Write-Host ('  游戏端口   : ' + $udpAddr.Port + '（Fika 自动使用，队友无需填写）') -ForegroundColor Green

    Save-ShareLink -RemoteHost $tcpAddr.Host -TcpPort $tcpAddr.Port -UdpPort $udpAddr.Port

    $launcherExe = Join-Path $script:RuntimeDir 'SPT.Launcher.exe'
    if ((Test-Path -LiteralPath $launcherExe) -and -not (Get-Process -Name 'SPT.Launcher' -ErrorAction SilentlyContinue)) {
        if (Confirm-Action '是否现在启动 SPT 启动器？') {
            $lr = Start-SptLauncher
            Write-Host ('  ' + $lr.Message) -ForegroundColor $(if ($lr.Ok) { 'Green' } else { 'Red' })
        }
    }

    Write-Host ''
    Write-Host '  下一步：' -ForegroundColor DarkCyan
    Write-Host '    1. 等待服务端控制台出现「服务端已开启」' -ForegroundColor Gray
    Write-Host '    2. 启动游戏（Fika 客户端设置已同步）' -ForegroundColor Gray
    Write-Host '    3. 把分享链接发给队友，对方运行 Fika客户端配置.exe 粘贴即可' -ForegroundColor Gray
    Pause-Screen
}

function Save-ShareLink {
    param([string]$RemoteHost, [int]$TcpPort, [int]$UdpPort)

    $link = 'fika://' + $RemoteHost + ':' + $TcpPort + '?udp=' + $UdpPort

    Write-Host ''
    Write-Bar '分享链接（发给队友）'
    Write-Host ('  ' + $link) -ForegroundColor Green

    try {
        Set-Clipboard -Value $link
        Write-Host '  已复制到剪贴板。' -ForegroundColor DarkGray
    }
    catch { }

    $file = Join-Path $script:ToolDir '联机邀请.txt'
    $content = $link + "`r`n`r`n"
    $content += "队友使用方法：`r`n"
    $content += "1. 把上面的链接复制给队友`r`n"
    $content += "2. 队友运行 Fika客户端配置.exe，粘贴链接`r`n"
    $content += "3. 脚本会自动把服务器地址写入 SPT 启动器`r`n"
    try {
        [System.IO.File]::WriteAllText($file, $content, (New-Object System.Text.UTF8Encoding($true)))
        Write-Host ('  已保存到：' + $file) -ForegroundColor DarkGray
    }
    catch { }
}

function Export-ShareLink {
    Clear-Screen
    Write-Bar '导出分享链接'

    $sp = Get-FikaServerConfigPath
    if (-not (Test-Path -LiteralPath $sp)) {
        Write-Host '  找不到 fika.jsonc，请先执行一键联机。' -ForegroundColor Red
        Pause-Screen; return
    }

    $c = Read-JsonFile -Path $sp
    $remoteHost = [string]$c.server.SPT.http.backendIp
    $tcpPort = [int]$c.server.SPT.http.port

    $udpPort = 0
    $e = Get-CfgEntry -Path (Get-FikaClientCfgPath) -Category 'Network' -Key 'UDP Port'
    if ($e -and $e.Value -match '^\d+$') { $udpPort = [int]$e.Value }

    if (-not $remoteHost -or $tcpPort -le 0) {
        Write-Host '  当前配置里没有有效的公网地址，请先执行一键联机。' -ForegroundColor Yellow
        Pause-Screen; return
    }
    if ($udpPort -le 0) { $udpPort = $tcpPort }

    Save-ShareLink -RemoteHost $remoteHost -TcpPort $tcpPort -UdpPort $udpPort
    Pause-Screen
}

# ============================================================
# Fika 本体安装（内嵌包）
# ============================================================
# __FIKA_PAYLOAD__
$script:FikaPayloadBase64 = ''

function Install-FikaPayload {
    if (-not $script:FikaPayloadBase64) {
        return [pscustomobject]@{ Ok = $false; Message = '当前是脚本版，未内嵌 Fika 包；请使用打包后的 exe。' }
    }

    $tmp = Join-Path $env:TEMP ('fikapkg_' + [guid]::NewGuid().ToString('N'))
    try {
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $zip = Join-Path $tmp 'p.zip'
        [System.IO.File]::WriteAllBytes($zip, [Convert]::FromBase64String($script:FikaPayloadBase64))

        $x = Join-Path $tmp 'x'
        Expand-Archive -LiteralPath $zip -DestinationPath $x -Force

        # 备份现有 Fika 客户端 / 服务端
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
        $oldClient = Join-Path $script:RootDir 'BepInEx\plugins\Fika'
        if (Test-Path -LiteralPath $oldClient) {
            Copy-Item -LiteralPath $oldClient -Destination (Join-Path $script:ToolDir ('Fika备份_' + $stamp + '_plugins')) -Recurse -Force -ErrorAction SilentlyContinue
        }
        $oldServer = Join-Path $script:RuntimeDir 'user\mods\fika-server\FikaServer.dll'
        if (Test-Path -LiteralPath $oldServer) {
            Copy-Item -LiteralPath $oldServer -Destination ($oldServer + '.' + $stamp + '.bak') -Force -ErrorAction SilentlyContinue
        }

        if (Test-Path -LiteralPath (Join-Path $x 'BepInEx')) {
            Copy-Item -LiteralPath (Join-Path $x 'BepInEx') -Destination $script:RootDir -Recurse -Force
        }
        if (Test-Path -LiteralPath (Join-Path $x 'SPT_Runtime')) {
            Get-ChildItem -LiteralPath (Join-Path $x 'SPT_Runtime') -Force | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination $script:RuntimeDir -Recurse -Force
            }
        }

        return [pscustomobject]@{ Ok = $true; Message = 'Fika 本体已安装（客户端 + 服务端 + Headless）。' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = ('安装失败：' + $_.Exception.Message) }
    }
    finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Show-InstallFika {
    Clear-Screen
    Write-Bar '安装 / 修复 Fika 本体'

    $clientDll = Join-Path $script:RootDir 'BepInEx\plugins\Fika\Fika.Core.dll'
    $headlessDll = Join-Path $script:RootDir 'BepInEx\plugins\Fika\Fika.Headless.dll'
    $serverDll = Join-Path $script:RuntimeDir 'user\mods\fika-server\FikaServer.dll'

    Write-Host ('  客户端 Fika.Core : ' + $(if (Test-Path -LiteralPath $clientDll) { '已安装' } else { '未安装' })) -ForegroundColor White
    Write-Host ('  Headless 插件    : ' + $(if (Test-Path -LiteralPath $headlessDll) { '已安装' } else { '未安装' })) -ForegroundColor White
    Write-Host ('  服务端 fika-server: ' + $(if (Test-Path -LiteralPath $serverDll) { '已安装' } else { '未安装' })) -ForegroundColor White
    Write-Host ''
    Write-Host '  将安装（或覆盖为）：Fika 客户端 2.4.6 / 服务端 2.4.2 / Headless 1.5.3' -ForegroundColor DarkGray
    Write-Host '  安装前会自动备份现有文件到工具目录。' -ForegroundColor DarkGray

    if (Get-Process -Name 'EscapeFromTarkov' -ErrorAction SilentlyContinue) {
        Write-Host ''
        Write-Host '  游戏正在运行，请先完全退出游戏再安装。' -ForegroundColor Yellow
        Pause-Screen; return
    }

    if (-not (Confirm-Action '确认安装 / 覆盖？')) { return }

    Write-Host ''
    Write-Host '  正在解包安装...' -ForegroundColor DarkGray
    $r = Install-FikaPayload
    if ($r.Ok) {
        Write-Host ('  [成功] ' + $r.Message) -ForegroundColor Green
        Write-Host '  请重启 SPT 服务端与游戏。' -ForegroundColor Yellow
    }
    else {
        Write-Host ('  [失败] ' + $r.Message) -ForegroundColor Red
    }
    Pause-Screen
}

# ============================================================
# Mod 管理（SP-Mod API）
# ============================================================
$script:SpModApi = 'https://sp-mod.com/api/v0'

function Invoke-SpModApi {
    param([string]$Path)

    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

    $url = $script:SpModApi + $Path
    try {
        $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 30 -Headers @{ 'Accept' = 'application/json'; 'User-Agent' = 'FikaHelper' }
        $json = [string]$resp.Content | ConvertFrom-Json
        if ($json.success -eq $false) {
            return [pscustomobject]@{ Ok = $false; Data = $null; Message = '接口返回失败' }
        }
        return [pscustomobject]@{ Ok = $true; Data = $json; Message = '' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Data = $null; Message = ('请求失败：' + $_.Exception.Message) }
    }
}

function Format-Downloads {
    param($Count)
    $n = 0
    try { $n = [long]$Count } catch { return '0' }
    if ($n -ge 1000000) { return ([math]::Round($n / 1000000.0, 1).ToString() + 'M') }
    if ($n -ge 1000) { return ([math]::Round($n / 1000.0, 1).ToString() + 'K') }
    return ([string]$n)
}

function Get-SpModList {
    param([string]$NameFilter = '', [switch]$Hot)

    $query = '?per_page=20'
    if ($NameFilter) {
        $query += '&filter%5Bname%5D=' + [uri]::EscapeDataString($NameFilter)
    }
    if ($Hot) { $query += '&sort=-downloads' }

    $r = Invoke-SpModApi -Path ('/mods' + $query)
    if (-not $r.Ok) { return $r }

    $list = @()
    foreach ($m in @($r.Data.data)) {
        $list += [pscustomobject]@{
            Id        = [int]$m.id
            Name      = [string]$m.name
            Guid      = [string]$m.guid
            Slug      = [string]$m.slug
            Teaser    = [string]$m.teaser
            Downloads = [long]$m.downloads
            Fika      = [bool]$m.fika_compatibility
        }
    }
    return [pscustomobject]@{ Ok = $true; Data = $list; Message = '' }
}

function Get-SpModVersions {
    param([int]$ModId)
    $r = Invoke-SpModApi -Path ('/mod/' + $ModId + '/versions')
    if (-not $r.Ok) { return $r }

    $list = @()
    foreach ($v in @($r.Data.data)) {
        $list += [pscustomobject]@{
            Version    = [string]$v.version
            Link       = [string]$v.link
            Size       = [long]$v.content_length
            SptVersion = ([string]$v.spt_version_constraint).Trim()
            Published  = [string]$v.published_at
        }
    }
    return [pscustomobject]@{ Ok = $true; Data = $list; Message = '' }
}

function Install-SpModPackage {
    param([string]$Url, [string]$ModName, [string]$Slug)

    $tmpRoot = Join-Path $env:TEMP ('spmod_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null
    $zip = Join-Path $tmpRoot 'mod.zip'

    try {
        Write-Host '  正在下载...' -ForegroundColor DarkGray
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
        Invoke-WebRequest -Uri $Url -OutFile $zip -UseBasicParsing -TimeoutSec 300 -Headers @{ 'User-Agent' = 'Mozilla/5.0' }

        $size = (Get-Item -LiteralPath $zip).Length
        if ($size -lt 1000) { throw '下载内容过小，可能不是有效压缩包。' }

        $extract = Join-Path $tmpRoot 'x'
        New-Item -ItemType Directory -Path $extract -Force | Out-Null
        try {
            Expand-Archive -LiteralPath $zip -DestinationPath $extract -Force
        }
        catch {
            throw '解压失败，可能不是 zip 格式。'
        }

        $hasBepInEx = Test-Path -LiteralPath (Join-Path $extract 'BepInEx')
        $hasUserMods = Test-Path -LiteralPath (Join-Path $extract 'user\mods')
        $hasSptRuntime = Test-Path -LiteralPath (Join-Path $extract 'SPT_Runtime')

        if ($hasBepInEx -or $hasSptRuntime -or $hasUserMods) {
            Write-Host '  检测到完整包结构，正在合并到 SPT 目录...' -ForegroundColor DarkGray
            if ($hasBepInEx) {
                Copy-Item -LiteralPath (Join-Path $extract 'BepInEx') -Destination $script:RootDir -Recurse -Force
            }
            if ($hasSptRuntime) {
                Get-ChildItem -LiteralPath (Join-Path $extract 'SPT_Runtime') -Force | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination $script:RuntimeDir -Recurse -Force
                }
            }
            if ($hasUserMods) {
                $dst = Join-Path $script:RuntimeDir 'user\mods'
                if (-not (Test-Path -LiteralPath $dst)) { New-Item -ItemType Directory -Path $dst -Force | Out-Null }
                Get-ChildItem -LiteralPath (Join-Path $extract 'user\mods') -Force | ForEach-Object {
                    Copy-Item -LiteralPath $_.FullName -Destination $dst -Recurse -Force
                }
            }
            return [pscustomobject]@{ Ok = $true; Message = '安装完成（已按包内目录结构合并）。' }
        }

        # 散装包：整个内容作为一个服务端 mod
        $safeName = $Slug
        if (-not $safeName) { $safeName = ($ModName -replace '[^\w\-\.]', '_') }
        $target = Join-Path $script:RuntimeDir ('user\mods\' + $safeName)
        if (Test-Path -LiteralPath $target) {
            Remove-Item -LiteralPath $target -Recurse -Force
        }
        Move-Item -LiteralPath $extract -Destination $target
        return [pscustomobject]@{ Ok = $true; Message = ('已安装到：' + $target) }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = $_.Exception.Message }
    }
    finally {
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Select-AndInstallMod {
    param($Mod)

    Clear-Screen
    Write-Bar ('安装 Mod：' + $Mod.Name)
    Write-Host ('  GUID     : ' + $(if ($Mod.Guid) { $Mod.Guid } else { '(未知)' })) -ForegroundColor DarkGray
    Write-Host ('  下载量   : ' + (Format-Downloads $Mod.Downloads)) -ForegroundColor DarkGray
    Write-Host ('  Fika 兼容: ' + $(if ($Mod.Fika) { '是' } else { '否/未知' })) -ForegroundColor DarkGray
    if ($Mod.Teaser) { Write-Host ('  简介     : ' + $Mod.Teaser) -ForegroundColor Gray }

    Write-Host ''
    Write-Host '  正在获取版本...' -ForegroundColor DarkGray
    $vr = Get-SpModVersions -ModId $Mod.Id
    if (-not $vr.Ok) {
        Write-Host ('  获取版本失败：' + $vr.Message) -ForegroundColor Red
        Pause-Screen; return
    }
    $versions = @($vr.Data)
    if ($versions.Count -eq 0) {
        Write-Host '  该 Mod 没有可用版本。' -ForegroundColor Yellow
        Pause-Screen; return
    }

    $i = 1
    foreach ($v in $versions | Select-Object -First 10) {
        $sizeText = if ($v.Size -gt 0) { [math]::Round($v.Size / 1MB, 2).ToString() + ' MB' } else { '未知' }
        Write-Host ('  [{0}] {1,-12} SPT: {2,-12} {3}' -f $i, $v.Version, $(if ($v.SptVersion) { $v.SptVersion } else { '任意' }), $sizeText) -ForegroundColor White
        $i++
    }
    Write-Host ''
    $pick = Read-Choice '选择版本序号（回车取消）'
    $idx = 0
    if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt ([Math]::Min(10, $versions.Count))) { return }

    $ver = $versions[$idx - 1]
    if (-not (Confirm-Action ('确认安装 ' + $Mod.Name + ' ' + $ver.Version + ' ？'))) { return }

    $r = Install-SpModPackage -Url $ver.Link -ModName $Mod.Name -Slug $Mod.Slug
    Write-Host ''
    if ($r.Ok) { Write-Host ('  [成功] ' + $r.Message) -ForegroundColor Green }
    else { Write-Host ('  [失败] ' + $r.Message) -ForegroundColor Red }
    Write-Host '  服务端 Mod 需重启服务端生效；客户端插件需重启游戏生效。' -ForegroundColor DarkGray
    Pause-Screen
}

function Show-SpModSearch {
    Clear-Screen
    Write-Bar '搜索 Mod'
    Write-Host '  直接回车可浏览下载量最高的 Mod。' -ForegroundColor DarkGray
    $key = Read-Text '  关键词（名称）'

    Write-Host ''
    Write-Host '  正在查询 sp-mod.com...' -ForegroundColor DarkGray
    $r = Get-SpModList -NameFilter $key -Hot:([string]::IsNullOrWhiteSpace($key))
    if (-not $r.Ok) {
        Write-Host ('  查询失败：' + $r.Message) -ForegroundColor Red
        Pause-Screen; return
    }
    $mods = @($r.Data)
    if ($mods.Count -eq 0) {
        Write-Host '  没有找到结果。' -ForegroundColor Yellow
        Pause-Screen; return
    }

    Clear-Screen
    Write-Bar '搜索结果'
    Write-Host ('  {0,-4} {1,-46} {2,-10} {3}' -f '序号', '名称', '下载量', 'Fika') -ForegroundColor DarkCyan
    Write-Host ('  ' + ('-' * 72)) -ForegroundColor DarkGray
    $i = 1
    foreach ($m in $mods) {
        $name = $m.Name
        if ($name.Length -gt 44) { $name = $name.Substring(0, 44) }
        $fika = if ($m.Fika) { '[兼容]' } else { '' }
        Write-Host ('  {0,-4} {1,-46} {2,-10} {3}' -f $i, $name, (Format-Downloads $m.Downloads), $fika) -ForegroundColor White
        $i++
    }
    Write-Host ''
    Write-Item 'B' '返回'
    $pick = Read-Choice '输入序号查看并安装'
    if ($pick -eq 'b' -or $pick -eq '') { return }

    $idx = 0
    if ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $mods.Count) {
        Select-AndInstallMod -Mod $mods[$idx - 1]
    }
}

function Get-InstalledMods {
    $list = @()

    $modsDir = Join-Path $script:RuntimeDir 'user\mods'
    $disabledDir = Join-Path $script:RuntimeDir 'user\mods-disabled'
    foreach ($pair in @(@($modsDir, $true), @($disabledDir, $false))) {
        $dir = $pair[0]; $enabled = $pair[1]
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($d in (Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $size = 0
            Get-ChildItem -LiteralPath $d.FullName -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $size += $_.Length }
            $list += [pscustomobject]@{
                Kind    = '服务端'
                Name    = $d.Name
                Path    = $d.FullName
                Enabled = $enabled
                Size    = $size
            }
        }
    }

    $pluginDir = Join-Path $script:RootDir 'BepInEx\plugins'
    if (Test-Path -LiteralPath $pluginDir) {
        foreach ($f in (Get-ChildItem -LiteralPath $pluginDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -eq '.dll' -or $_.Name -like '*.dll.disabled' } | Sort-Object Name)) {
            if ($f.Name -eq 'Fika.Core.dll') { continue }
            $list += [pscustomobject]@{
                Kind    = '客户端'
                Name    = $f.Name
                Path    = $f.FullName
                Enabled = ($f.Extension -eq '.dll')
                Size    = $f.Length
            }
        }
    }

    return $list
}

function Show-InstalledMods {
    while ($true) {
        Clear-Screen
        Write-Bar '已安装 Mod / 插件'
        $mods = @(Get-InstalledMods)
        if ($mods.Count -eq 0) {
            Write-Host '  （没有可管理的 Mod）' -ForegroundColor DarkGray
            Pause-Screen; return
        }

        Write-Host ('  {0,-4} {1,-6} {2,-42} {3,-8} {4}' -f '序号', '类型', '名称', '状态', '大小') -ForegroundColor DarkCyan
        Write-Host ('  ' + ('-' * 76)) -ForegroundColor DarkGray
        $i = 1
        foreach ($m in $mods) {
            $name = $m.Name
            if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
            $state = if ($m.Enabled) { '启用' } else { '禁用' }
            Write-Host ('  {0,-4} {1,-6} {2,-42} {3,-8} {4}' -f $i, $m.Kind, $name, $state, ([math]::Round($m.Size / 1MB, 2).ToString() + 'M')) -ForegroundColor $(if ($m.Enabled) { 'White' } else { 'DarkGray' })
            $i++
        }

        Write-Host ''
        Write-Item 'B' '返回'
        $pick = Read-Choice '输入序号切换启用/禁用，输入 D 删除'
        if ($pick -eq 'b' -or $pick -eq '') { return }

        if ($pick -eq 'd' -or $pick -eq 'D') {
            $delIdx = Read-Choice '请输入要删除的序号'
            $di = 0
            if ([int]::TryParse($delIdx, [ref]$di) -and $di -ge 1 -and $di -le $mods.Count) {
                $target = $mods[$di - 1]
                if (Confirm-Action ('确认删除 ' + $target.Name + ' ？（会移到 mods-backup 或 plugins-backup）')) {
                    try {
                        if ($target.Kind -eq '服务端') {
                            $backup = Join-Path $script:RuntimeDir 'user\mods-backup'
                            if (-not (Test-Path -LiteralPath $backup)) { New-Item -ItemType Directory -Path $backup -Force | Out-Null }
                            Move-Item -LiteralPath $target.Path -Destination (Join-Path $backup ((Get-Date -Format 'yyyyMMdd-HHmmss') + '_' + $target.Name)) -Force
                        }
                        else {
                            $backup = Join-Path $script:RootDir 'BepInEx\plugins-backup'
                            if (-not (Test-Path -LiteralPath $backup)) { New-Item -ItemType Directory -Path $backup -Force | Out-Null }
                            Move-Item -LiteralPath $target.Path -Destination (Join-Path $backup $target.Name) -Force
                        }
                        Write-Host '  已移到备份目录。' -ForegroundColor Green
                    }
                    catch {
                        Write-Host ('  删除失败：' + $_.Exception.Message) -ForegroundColor Red
                    }
                    Start-Sleep -Seconds 1
                }
            }
            continue
        }

        $idx = 0
        if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt $mods.Count) { continue }
        $m = $mods[$idx - 1]

        try {
            if ($m.Kind -eq '服务端') {
                $targetDir = Join-Path $script:RuntimeDir ('user\' + $(if ($m.Enabled) { 'mods-disabled' } else { 'mods' }))
                if (-not (Test-Path -LiteralPath $targetDir)) { New-Item -ItemType Directory -Path $targetDir -Force | Out-Null }
                Move-Item -LiteralPath $m.Path -Destination (Join-Path $targetDir $m.Name) -Force
            }
            else {
                if ($m.Enabled) {
                    Move-Item -LiteralPath $m.Path -Destination ($m.Path + '.disabled') -Force
                }
                else {
                    $plain = $m.Path.Substring(0, $m.Path.Length - '.disabled'.Length)
                    if (Test-Path -LiteralPath $plain) {
                        Write-Host '  同名 dll 已存在，请先处理冲突。' -ForegroundColor Red
                        Start-Sleep -Seconds 1
                        continue
                    }
                    Move-Item -LiteralPath $m.Path -Destination $plain -Force
                }
            }
            Write-Host ('  已' + $(if ($m.Enabled) { '禁用' } else { '启用' }) + '：' + $m.Name) -ForegroundColor Green
        }
        catch {
            Write-Host ('  操作失败：' + $_.Exception.Message) -ForegroundColor Red
        }
        Start-Sleep -Seconds 1
    }
}

# ============================================================
# 本地 Mod 导入
# ============================================================
function Get-7zExe {
    foreach ($p in @('C:\Program Files\7-Zip\7z.exe', 'C:\Program Files (x86)\7-Zip\7z.exe')) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    $cmd = Get-Command 7z -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Resolve-ModPackageRoot {
    param([string]$Dir)

    $markers = @('BepInEx', 'user', 'SPT_Runtime', 'EscapeFromTarkov_Data')
    foreach ($m in $markers) {
        if (Test-Path -LiteralPath (Join-Path $Dir $m)) { return $Dir }
    }

    $children = @(Get-ChildItem -LiteralPath $Dir -Directory -ErrorAction SilentlyContinue)
    if ($children.Count -eq 1) {
        $one = $children[0].FullName
        foreach ($m in $markers) {
            if (Test-Path -LiteralPath (Join-Path $one $m)) { return $one }
        }
        return $one
    }
    return $Dir
}

function Copy-ModTree {
    param([string]$Source, [string]$Destination, [string]$SkipPrefix = '')

    $count = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $Source -Recurse -File -ErrorAction SilentlyContinue)) {
        $rel = $f.FullName.Substring($Source.Length).TrimStart('\')
        if ($SkipPrefix -and $rel.StartsWith($SkipPrefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        $dst = Join-Path $Destination $rel
        $dstDir = Split-Path $dst -Parent
        if ($dstDir -and -not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
        Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
        $count++
    }
    return $count
}

function Install-ModPackageDirectory {
    param([string]$Dir, [string]$Name)

    $root = Resolve-ModPackageRoot -Dir $Dir
    $installed = 0
    $targets = @()

    foreach ($d in @('BepInEx', 'user', 'EscapeFromTarkov_Data')) {
        $src = Join-Path $root $d
        if (Test-Path -LiteralPath $src) {
            $skip = ''
            if ($d -eq 'BepInEx') { $skip = 'config\' }
            $installed += Copy-ModTree -Source $src -Destination (Join-Path $script:RootDir $d) -SkipPrefix $skip
            $targets += $d
        }
    }

    $srcRt = Join-Path $root 'SPT_Runtime'
    if (Test-Path -LiteralPath $srcRt) {
        $installed += Copy-ModTree -Source $srcRt -Destination $script:RuntimeDir
        $targets += 'SPT_Runtime'
    }

    if ($targets.Count -eq 0) {
        $dlls = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.dll' -ErrorAction SilentlyContinue)
        if (Test-Path -LiteralPath (Join-Path $root 'package.json')) {
            $dst = Join-Path $script:RuntimeDir ('user\mods\' + $Name)
            $installed += Copy-ModTree -Source $root -Destination $dst
            $targets += ('user\mods\' + $Name)
        }
        elseif ($dlls.Count -gt 0) {
            $dst = Join-Path $script:RootDir ('BepInEx\plugins\' + $Name)
            $installed += Copy-ModTree -Source $root -Destination $dst
            $targets += ('BepInEx\plugins\' + $Name)
        }
        else {
            return [pscustomobject]@{ Ok = $false; Files = 0; Targets = @(); Message = '没有识别到 BepInEx / user / SPT_Runtime / dll。' }
        }
    }

    return [pscustomobject]@{ Ok = $true; Files = $installed; Targets = $targets; Message = ('已安装 ' + $installed + ' 个文件 → ' + ($targets -join '，')) }
}

function Import-LocalMods {
    Clear-Screen
    Write-Bar '导入本地 Mod'
    Write-Host '  支持 zip / 7z / rar，或解压后的 Mod 文件夹。' -ForegroundColor DarkGray
    Write-Host '  填一个文件夹时，会自动扫描里面的压缩包。' -ForegroundColor DarkGray
    Write-Host ('  示例：' + 'F:\桌面') -ForegroundColor DarkGray
    Write-Host ''

    if (Get-Process -Name 'EscapeFromTarkov' -ErrorAction SilentlyContinue) {
        Write-Host '  游戏正在运行，请先完全退出游戏再导入。' -ForegroundColor Red
        Pause-Screen
        return
    }

    $inputPath = Read-Text 'Mod 路径（压缩包或文件夹）'
    if (-not $inputPath) { return }
    $inputPath = $inputPath.Trim('"').Trim("'")
    if (-not (Test-Path -LiteralPath $inputPath)) {
        Write-Host '  路径不存在。' -ForegroundColor Red
        Pause-Screen
        return
    }

    $items = @()
    $item = Get-Item -LiteralPath $inputPath
    if ($item.PSIsContainer) {
        $archives = @(Get-ChildItem -LiteralPath $item.FullName -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -match '^\.(zip|7z|rar)$' })
        foreach ($f in $archives) {
            $items += [pscustomobject]@{ Path = $f.FullName; Name = [IO.Path]::GetFileNameWithoutExtension($f.Name); Kind = 'archive' }
        }
        if ($items.Count -eq 0) {
            $items += [pscustomobject]@{ Path = $item.FullName; Name = $item.Name; Kind = 'folder' }
        }
    }
    else {
        $items += [pscustomobject]@{ Path = $item.FullName; Name = [IO.Path]::GetFileNameWithoutExtension($item.Name); Kind = 'archive' }
    }

    Write-Host ''
    Write-Host ('  找到 ' + $items.Count + ' 个 Mod：') -ForegroundColor White
    foreach ($i in $items) { Write-Host ('    - ' + (Split-Path $i.Path -Leaf)) -ForegroundColor Gray }

    if (-not (Confirm-Action '确认导入？同名文件会被覆盖，BepInEx\config 会保留。')) { return }

    $sevenZip = Get-7zExe
    $ok = 0
    $fail = 0

    foreach ($i in $items) {
        Write-Host ''
        Write-Host ('  正在处理：' + (Split-Path $i.Path -Leaf)) -ForegroundColor Cyan
        $tmp = Join-Path $env:TEMP ('fikamod_' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        try {
            if ($i.Kind -eq 'folder') {
                $r = Install-ModPackageDirectory -Dir $i.Path -Name $i.Name
            }
            elseif ($i.Path -match '\.zip$') {
                Expand-Archive -LiteralPath $i.Path -DestinationPath $tmp -Force
                $r = Install-ModPackageDirectory -Dir $tmp -Name $i.Name
            }
            elseif ($sevenZip) {
                $out = & $sevenZip x $i.Path ('-o' + $tmp) '-y' 2>&1
                if ($LASTEXITCODE -ne 0) { throw ('解压失败：' + (($out | Select-Object -First 3) -join ' ')) }
                $r = Install-ModPackageDirectory -Dir $tmp -Name $i.Name
            }
            else {
                $r = [pscustomobject]@{ Ok = $false; Files = 0; Targets = @(); Message = ('没有 7-Zip，无法解压 ' + [IO.Path]::GetExtension($i.Path)) }
            }

            if ($r.Ok) {
                Write-Host ('    [OK] ' + $r.Message) -ForegroundColor Green
                $ok++
            }
            else {
                Write-Host ('    [失败] ' + $r.Message) -ForegroundColor Red
                $fail++
            }
        }
        catch {
            Write-Host ('    [失败] ' + $_.Exception.Message) -ForegroundColor Red
            $fail++
        }
        finally {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host ''
    Write-Host ('  完成：成功 ' + $ok + ' 个，失败 ' + $fail + ' 个') -ForegroundColor $(if ($fail -gt 0) { 'Yellow' } else { 'Green' })
    if ($ok -gt 0) {
        Write-Host '  请完全退出游戏再重新进。' -ForegroundColor Yellow
        Write-Host '  队友也需要装同样的 Mod，可用「11 Mod 清单导出」生成清单发给他们。' -ForegroundColor Gray
    }
    Pause-Screen
}

function Show-ModManager {
    while ($true) {
        Clear-Screen
        Write-Bar 'Mod 管理（sp-mod.com）'
        Write-Host '  服务端 Mod 装到 user\mods，客户端插件装到 BepInEx\plugins' -ForegroundColor DarkGray
        Write-Host ''
        Write-Item '1' '搜索 Mod 并安装'
        Write-Item '2' '浏览热门 Mod'
        Write-Item '3' '管理已安装的 Mod / 插件'
        Write-Item '4' '导入本地 Mod（zip / 7z / rar / 文件夹）'
        Write-Item '0' '返回主菜单'
        $c = Read-Choice '请选择'

        switch ($c) {
            '1' { Show-SpModSearch }
            '2' {
                $backup = $null
                Clear-Screen
                Write-Bar '热门 Mod'
                Write-Host '  正在查询...' -ForegroundColor DarkGray
                $r = Get-SpModList -Hot
                if (-not $r.Ok) {
                    Write-Host ('  查询失败：' + $r.Message) -ForegroundColor Red
                    Pause-Screen
                }
                else {
                    $mods = @($r.Data)
                    if ($mods.Count -eq 0) { Write-Host '  无数据。' -ForegroundColor Yellow; Pause-Screen; continue }
                    $i = 1
                    foreach ($m in $mods) {
                        $name = $m.Name
                        if ($name.Length -gt 44) { $name = $name.Substring(0, 44) }
                        Write-Host ('  [{0}] {1,-46} {2,-8} {3}' -f $i, $name, (Format-Downloads $m.Downloads), $(if ($m.Fika) { '[兼容]' } else { '' })) -ForegroundColor White
                        $i++
                    }
                    Write-Host ''
                    Write-Item 'B' '返回'
                    $pick = Read-Choice '输入序号安装'
                    if ($pick -ne 'b' -and $pick -ne '') {
                        $idx = 0
                        if ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $mods.Count) {
                            Select-AndInstallMod -Mod $mods[$idx - 1]
                        }
                    }
                }
            }
            '3' { Show-InstalledMods }
            '4' { Import-LocalMods }
            '0' { return }
        }
    }
}
function Edit-AccessKey {
    Clear-Screen
    Write-Bar '设置访问密钥'
    Write-Host '  访问密钥在樱花面板 → 用户信息 页面复制。' -ForegroundColor DarkGray
    Write-Host '  使用 Windows DPAPI 加密保存，仅当前用户可解密。' -ForegroundColor DarkGray
    Write-Host ''

    $cfg = Read-FrpConfig
    $has = [bool]($cfg -and $cfg.AccessKeyProtected)
    if ($has) { Write-Host '  已保存密钥。输入新值覆盖，输入 - 清除。' -ForegroundColor DarkGray }

    $key = Read-Text '  访问密钥（回车取消）'
    if (-not $key) { return }

    if ($key -eq '-') {
        if ($cfg) { $cfg.AccessKeyProtected = ''; Save-FrpConfig -Config $cfg }
        Write-Host '  已清除。' -ForegroundColor Green
        Pause-Screen; return
    }

    Write-Host '  正在验证...' -ForegroundColor DarkGray
    $r = Invoke-FrpApi -Path '/user/info' -Token $key
    if ($r.Ok) {
        $name = ''
        if ($r.Data.PSObject.Properties.Name -contains 'name') { $name = [string]$r.Data.name }
        Write-Host ('  验证通过，账号：' + $name) -ForegroundColor Green
    }
    else {
        Write-Host ('  验证失败：' + $r.Message) -ForegroundColor Red
        if (-not (Confirm-Action '仍然保存吗？')) { return }
    }

    $protected = ''
    try { $protected = Protect-Secret -Plain $key }
    catch {
        Write-Host ('  加密失败：' + $_.Exception.Message) -ForegroundColor Red
        Pause-Screen; return
    }

    $newCfg = [pscustomobject]@{
        AccessKeyProtected = $protected
        AccountName        = $(if ($r.Ok -and $name) { $name } else { '' })
        UpdatedAt          = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }
    Save-FrpConfig -Config $newCfg
    Write-Host '  已保存。' -ForegroundColor Green
    Pause-Screen
}

function Show-CurrentConfig {
    Clear-Screen
    Write-Bar '当前配置'

    $tr = Get-FrpTunnels
    if ($tr.Ok) {
        foreach ($t in @($tr.Data)) {
            Write-Host ('  隧道 ' + $t.Name + '  ' + $t.Type.ToUpper() + '  本地 ' + $t.LocalPort + ' -> 远程 ' + $t.Remote) -ForegroundColor White
        }
    }
    else {
        Write-Host ('  隧道读取失败：' + $tr.Message) -ForegroundColor Yellow
    }

    Write-Host ''
    $sp = Get-FikaServerConfigPath
    if (Test-Path -LiteralPath $sp) {
        try {
            $c = Read-JsonFile -Path $sp
            Write-Host '  fika.jsonc:' -ForegroundColor DarkCyan
            Write-Host ('    ip         : ' + $c.server.SPT.http.ip) -ForegroundColor Gray
            Write-Host ('    port       : ' + $c.server.SPT.http.port) -ForegroundColor Gray
            Write-Host ('    backendIp  : ' + $c.server.SPT.http.backendIp) -ForegroundColor Gray
            Write-Host ('    backendPort: ' + $c.server.SPT.http.backendPort) -ForegroundColor Gray
        }
        catch { Write-Host '  fika.jsonc 解析失败。' -ForegroundColor Red }
    }
    else { Write-Host '  未找到 fika.jsonc。' -ForegroundColor Red }

    Write-Host ''
    $cp = Get-FikaClientCfgPath
    if (Test-Path -LiteralPath $cp) {
        Write-Host '  Fika 客户端:' -ForegroundColor DarkCyan
        foreach ($k in @('Force IP', 'UDP Port', 'Use NAT Punching', 'Use Fika NAT Punch Server', 'Use Port Mapping')) {
            $e = Get-CfgEntry -Path $cp -Category 'Network' -Key $k
            $v = if ($e) { $e.Value } else { '(未找到)' }
            Write-Host ('    {0,-26}: {1}' -f $k, $v) -ForegroundColor Gray
        }
    }
    else { Write-Host '  未找到 com.fika.core.cfg。' -ForegroundColor Red }

    Write-Host ''
    $p = @(Get-FrpProcesses)
    Write-Host ('  frpc 状态: ' + $(if ($p.Count -gt 0) { '运行中 (PID ' + $p[0].Id + ')' } else { '未运行' })) -ForegroundColor $(if ($p.Count -gt 0) { 'Green' } else { 'DarkGray' })
    Pause-Screen
}

function Invoke-Diagnose {
    Clear-Screen
    Write-Bar '诊断'
    $logPath = Join-Path $script:ToolDir 'Fika联机助手.diagnose.log'
    Remove-Item -LiteralPath $logPath -ErrorAction SilentlyContinue

    $steps = @(
        @{ Name = 'SPT 目录'; Run = { return ('根目录 ' + $script:RootDir) } },
        @{ Name = 'fika.jsonc'; Run = { $p = Get-FikaServerConfigPath; if (Test-Path -LiteralPath $p) { return '存在' }; return '缺失' } },
        @{ Name = 'Fika 客户端配置'; Run = { $p = Get-FikaClientCfgPath; if (Test-Path -LiteralPath $p) { return '存在' }; return '缺失' } },
        @{ Name = '访问密钥'; Run = { if (Get-FrpAccessKey) { return '可解密' }; return '未配置或无法解密' } },
        @{ Name = '樱花 API /tunnels'; Run = { $r = Get-FrpTunnels; if (-not $r.Ok) { return ('失败：' + $r.Message) }; return ('隧道 ' + @($r.Data).Count + ' 条') } },
        @{ Name = '樱花 API /nodes'; Run = { $r = Get-FrpNodes; if (-not $r.Ok) { return ('失败：' + $r.Message) }; return ('节点 ' + $r.Data.Count + ' 个') } },
        @{ Name = 'frpc'; Run = { $p = Get-FrpExePath; if (Test-Path -LiteralPath $p) { return ('存在 ' + [math]::Round((Get-Item $p).Length / 1MB, 2) + ' MB') }; return '未下载' } },
        @{ Name = 'frpc 进程'; Run = { return ('' + @(Get-FrpProcesses).Count + ' 个') } }
    )

    $fail = 0
    foreach ($s in $steps) {
        try {
            $r = & $s.Run
            Write-Host ('  [OK]   ' + $s.Name + ' -> ' + $r) -ForegroundColor Green
            Add-Content -LiteralPath $logPath -Value ('[OK] ' + $s.Name + ' -> ' + $r) -Encoding UTF8
        }
        catch {
            $fail++
            Write-Host ('  [FAIL] ' + $s.Name + ' -> ' + $_.Exception.Message) -ForegroundColor Red
            Add-Content -LiteralPath $logPath -Value ('[FAIL] ' + $s.Name + ' -> ' + $_.Exception.Message) -Encoding UTF8
        }
    }
    Write-Host ''
    if ($fail -eq 0) { Write-Host '  全部通过。' -ForegroundColor Green }
    else { Write-Host ('  失败 ' + $fail + ' 项，详见 ' + $logPath) -ForegroundColor Yellow }
    Pause-Screen
}

# ============================================================
# 通用工具：CRC32 / 管理员 / 启动器
# ============================================================
function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    catch { return $false }
}

function Ensure-Crc32Type {
    if ('FikaTool.Crc32' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
namespace FikaTool {
    public static class Crc32 {
        static readonly uint[] Table = CreateTable();
        static uint[] CreateTable() {
            var t = new uint[256];
            for (uint i = 0; i < 256; i++) {
                uint c = i;
                for (int k = 0; k < 8; k++) { c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1); }
                t[i] = c;
            }
            return t;
        }
        public static string ComputeHex(string path) {
            uint crc = 0xFFFFFFFFu;
            using (var fs = File.OpenRead(path)) {
                var buf = new byte[65536];
                int n;
                while ((n = fs.Read(buf, 0, buf.Length)) > 0) {
                    for (int i = 0; i < n; i++) { crc = Table[(int)((crc ^ buf[i]) & 0xFF)] ^ (crc >> 8); }
                }
            }
            crc ^= 0xFFFFFFFFu;
            return crc.ToString("X8");
        }
    }
}
'@
}

function Get-FileCrc32 {
    param([string]$Path)
    Ensure-Crc32Type
    return [FikaTool.Crc32]::ComputeHex($Path)
}

function Get-LauncherSettingsPath { return (Join-Path $script:RuntimeDir 'user\Launcher\LauncherSettings.json') }

function Get-LauncherServers {
    $p = Get-LauncherSettingsPath
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    try { $j = Read-JsonFile -Path $p; return @($j.Servers) } catch { return @() }
}

function Save-LauncherServers {
    param($Servers)
    $p = Get-LauncherSettingsPath
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    try {
        $j = Read-JsonFile -Path $p
        $j | Add-Member -NotePropertyName Servers -NotePropertyValue @($Servers) -Force
        Save-JsonFile -Path $p -Object $j
        return $true
    }
    catch { return $false }
}

function Set-LauncherServer {
    param([string]$Address, [string]$Name)
    if (-not (Test-Path -LiteralPath (Get-LauncherSettingsPath))) { return $false }
    $servers = Get-LauncherServers
    $out = @()
    $found = $false
    foreach ($s in $servers) {
        if ($null -eq $s) { continue }
        if ([string]$s.IpAddress -eq $Address) {
            $out += [pscustomobject]@{ Name = $Name; IpAddress = $Address; ServerId = $s.ServerId }
            $found = $true
        }
        else {
            $out += [pscustomobject]@{ Name = [string]$s.Name; IpAddress = [string]$s.IpAddress; ServerId = [string]$s.ServerId }
        }
    }
    if (-not $found) {
        $out += [pscustomobject]@{
            Name      = $Name
            IpAddress = $Address
            ServerId  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds().ToString()
        }
    }
    return (Save-LauncherServers -Servers $out)
}

function Get-CfgValueSafe {
    param([string]$Path, [string]$Key)
    $e = Get-CfgEntry -Path $Path -Category 'Network' -Key $Key
    if ($e) { return [string]$e.Value }
    return $null
}

# ============================================================
# 一键体检 / 自动修复
# ============================================================
$script:HCRows = @()

function Add-HCRow {
    param([string]$Name, [string]$Status, [string]$Detail)
    $script:HCRows += [pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail }
}

function Invoke-HealthCheck {
    param([switch]$AutoFix)

    $script:HCRows = @()

    $sp = Get-FikaServerConfigPath
    $cfg = $null
    $port = 0
    $backendIp = ''
    $backendPort = 0

    if (-not (Test-Path -LiteralPath $sp)) {
        Add-HCRow 'fika.jsonc' 'FAIL' '文件缺失'
    }
    else {
        try {
            $cfg = Read-JsonFile -Path $sp
            $port = [int]$cfg.server.SPT.http.port
            $backendIp = [string]$cfg.server.SPT.http.backendIp
            $backendPort = [int]$cfg.server.SPT.http.backendPort
        }
        catch { }
        if ($port -le 0 -or $port -gt 65535) {
            Add-HCRow 'fika.jsonc' 'FAIL' '端口无效或无法解析'
        }
        else {
            Add-HCRow 'fika.jsonc' 'OK' ('port=' + $port + '，backendIp=' + $backendIp + '，backendPort=' + $backendPort)
        }
    }

    # http.json 端口必须与 Fika 端口一致
    $hp = Get-SptHttpPath
    $httpPort = 0
    if (Test-Path -LiteralPath $hp) {
        try { $httpPort = [int](Read-JsonFile -Path $hp).port } catch { }
    }
    if ($httpPort -le 0) {
        Add-HCRow 'http.json' 'WARN' '无法读取端口'
    }
    elseif ($port -gt 0 -and $httpPort -ne $port) {
        if ($AutoFix) {
            try {
                $h = Read-JsonFile -Path $hp
                $h.port = $port
                Save-JsonFile -Path $hp -Object $h
                Add-HCRow 'http.json' 'FIX' ('端口 ' + $httpPort + ' -> ' + $port)
            }
            catch { Add-HCRow 'http.json' 'FAIL' ('修复失败：' + $_.Exception.Message) }
        }
        else { Add-HCRow 'http.json' 'WARN' ('端口 ' + $httpPort + ' 与 Fika ' + $port + ' 不一致') }
    }
    else {
        Add-HCRow 'http.json' 'OK' ('端口 ' + $httpPort)
    }

    # Fika 客户端配置
    $cp = Get-FikaClientCfgPath
    if (-not (Test-Path -LiteralPath $cp)) {
        Add-HCRow 'Fika 客户端配置' 'FAIL' '缺失（先启动一次游戏生成）'
    }
    else {
        $force = Get-CfgValueSafe -Path $cp -Key 'Force IP'
        $udp = Get-CfgValueSafe -Path $cp -Key 'UDP Port'
        $nat = Get-CfgValueSafe -Path $cp -Key 'Use NAT Punching'
        $fnat = Get-CfgValueSafe -Path $cp -Key 'Use Fika NAT Punch Server'
        $upnp = Get-CfgValueSafe -Path $cp -Key 'Use Port Mapping'

        $bad = @()
        if ($null -ne $force -and $force -ne $backendIp) { $bad += ('Force IP=' + $force) }
        if ($backendPort -gt 0 -and $null -ne $udp -and $udp -ne [string]$backendPort) { $bad += ('UDP Port=' + $udp) }
        if ($nat -ne 'false') { $bad += ('NAT=' + $nat) }
        if ($fnat -ne 'false') { $bad += ('FikaNAT=' + $fnat) }
        if ($upnp -ne 'false') { $bad += ('UPnP=' + $upnp) }

        if ($bad.Count -eq 0) {
            Add-HCRow 'Fika 客户端配置' 'OK' ('Force IP=' + $force + '，UDP Port=' + $udp + '，NAT/UPnP 已关闭')
        }
        elseif ($AutoFix -and $backendIp) {
            $null = Set-FikaClientValue -Key 'Force IP' -Value $backendIp
            if ($backendPort -gt 0) { $null = Set-FikaClientValue -Key 'UDP Port' -Value ([string]$backendPort) }
            $null = Set-FikaClientValue -Key 'Use NAT Punching' -Value 'false'
            $null = Set-FikaClientValue -Key 'Use Fika NAT Punch Server' -Value 'false'
            $null = Set-FikaClientValue -Key 'Use Port Mapping' -Value 'false'
            Add-HCRow 'Fika 客户端配置' 'FIX' ('已同步（' + ($bad -join '，') + '）')
        }
        else {
            Add-HCRow 'Fika 客户端配置' 'WARN' ($bad -join '，')
        }
    }

    # frpc
    if (-not (Test-Path -LiteralPath (Get-FrpExePath))) {
        Add-HCRow 'frpc' 'FAIL' '未下载'
    }
    else {
        $pcount = @(Get-FrpProcesses).Count
        if ($pcount -gt 0) { Add-HCRow 'frpc' 'OK' ('运行中（' + $pcount + ' 个进程）') }
        else { Add-HCRow 'frpc' 'WARN' '已就绪但未运行（联机时点「一键联机」）' }
    }

    # 服务端与监听
    $srv = @(Get-Process -Name 'SPT.Server' -ErrorAction SilentlyContinue)
    $listen = $false
    if ($port -gt 0) {
        try { $listen = @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue).Count -gt 0 } catch { }
    }
    if ($srv.Count -eq 0) {
        Add-HCRow 'SPT 服务端' 'WARN' '未运行'
    }
    elseif ($listen) {
        Add-HCRow 'SPT 服务端' 'OK' ('运行中，端口 ' + $port + ' 已监听')
    }
    else {
        Add-HCRow 'SPT 服务端' 'WARN' ('运行中，但端口 ' + $port + ' 尚未监听（可能还在启动）')
    }

    # 防火墙
    $ruleOk = $false
    try {
        & netsh advfirewall firewall show rule name="Fika SPT Server" *> $null
        $ruleOk = ($LASTEXITCODE -eq 0)
    }
    catch { }
    if ($ruleOk) {
        Add-HCRow '防火墙' 'OK' '已放行 Fika SPT Server'
    }
    elseif (-not (Test-IsAdmin)) {
        Add-HCRow '防火墙' 'WARN' '未放行（以管理员身份运行本工具可自动添加）'
    }
    elseif ($AutoFix) {
        try {
            $exePath = Join-Path $script:RuntimeDir 'SPT.Server.exe'
            & netsh advfirewall firewall add rule name="Fika SPT Server" dir=in action=allow ('program="' + $exePath + '"') enable=yes profile=any *> $null
            if ($port -gt 0) {
                & netsh advfirewall firewall add rule name=("Fika UDP " + $port) dir=in action=allow protocol=UDP ('localport=' + $port) enable=yes profile=any *> $null
            }
            Add-HCRow '防火墙' 'FIX' '已添加放行规则'
        }
        catch { Add-HCRow '防火墙' 'FAIL' ('添加失败：' + $_.Exception.Message) }
    }
    else {
        Add-HCRow '防火墙' 'WARN' '未放行（可在自动修复时添加）'
    }

    # Headless forceIp
    if ($cfg -and $port -gt 0) {
        $want = 'https://127.0.0.1:' + $port
        $have = ''
        try { $have = [string]$cfg.headless.scripts.forceIp } catch { }
        if ($have -eq $want) {
            Add-HCRow 'Headless 配置' 'OK' $have
        }
        elseif ($AutoFix -and $cfg.headless) {
            try {
                $cfg.headless.scripts.forceIp = $want
                Save-JsonFile -Path $sp -Object $cfg
                Add-HCRow 'Headless 配置' 'FIX' ($have + ' -> ' + $want)
            }
            catch { Add-HCRow 'Headless 配置' 'WARN' ('修正失败：' + $_.Exception.Message) }
        }
        else {
            Add-HCRow 'Headless 配置' 'WARN' ('forceIp=' + $have + '，建议改为 ' + $want)
        }
    }

    # 网页端汉化
    $web = Join-Path $script:RuntimeDir 'SPT_Data\database\locales\web\zh-cn.json'
    if (Test-Path -LiteralPath $web) {
        Add-HCRow '网页端汉化' 'OK' 'zh-cn.json 已存在'
    }
    elseif ($AutoFix -and (Test-Path -LiteralPath (Join-Path $script:RuntimeDir 'SPT_Data\database\locales\web\ch.json'))) {
        try {
            Copy-Item -LiteralPath (Join-Path $script:RuntimeDir 'SPT_Data\database\locales\web\ch.json') -Destination $web -Force
            Add-HCRow '网页端汉化' 'FIX' '已由 ch.json 生成 zh-cn.json'
        }
        catch { Add-HCRow '网页端汉化' 'WARN' '生成失败' }
    }
    else {
        Add-HCRow '网页端汉化' 'WARN' '缺少 zh-cn.json（重新执行安装/修复 Fika 本体可恢复）'
    }

    # 启动器服务器条目
    $addr = ''
    if ($backendIp -and $backendPort -gt 0) { $addr = $backendIp + ':' + $backendPort }
    if (-not $addr) {
        Add-HCRow '启动器条目' 'WARN' '无法确定公网地址'
    }
    else {
        $found = @(Get-LauncherServers | Where-Object { $null -ne $_ -and [string]$_.IpAddress -eq $addr }).Count -gt 0
        if ($found) {
            Add-HCRow '启动器条目' 'OK' $addr
        }
        elseif ($AutoFix) {
            if (Set-LauncherServer -Address $addr -Name ('Fika 联机 (' + $backendPort + ')')) {
                Add-HCRow '启动器条目' 'FIX' ('已添加 ' + $addr)
            }
            else { Add-HCRow '启动器条目' 'WARN' '写入启动器失败' }
        }
        else {
            Add-HCRow '启动器条目' 'WARN' ('启动器里没有 ' + $addr)
        }
    }

    # 输出
    if (-not $AutoFix) { Clear-Screen; Write-Bar '一键体检' }
    else { Write-Host ''; Write-Bar '修复结果' }

    $okCount = 0
    $warnCount = 0
    $failCount = 0
    foreach ($r in $script:HCRows) {
        $color = 'White'
        switch ($r.Status) {
            'OK' { $color = 'Green'; $okCount++ }
            'FIX' { $color = 'Cyan'; $okCount++ }
            'WARN' { $color = 'Yellow'; $warnCount++ }
            default { $color = 'Red'; $failCount++ }
        }
        Write-Host ('  [' + $r.Status.PadRight(4) + '] ' + $r.Name.PadRight(16) + ' ' + $r.Detail) -ForegroundColor $color
    }

    Write-Host ''
    Write-Host ('  正常 ' + $okCount + ' 项，警告 ' + $warnCount + ' 项，失败 ' + $failCount + ' 项') -ForegroundColor $(if ($failCount -gt 0) { 'Red' } elseif ($warnCount -gt 0) { 'Yellow' } else { 'Green' })
    return ($failCount -eq 0 -and $warnCount -eq 0)
}

function Show-HealthCheck {
    Invoke-HealthCheck | Out-Null
    Write-Host ''
    if (-not (Confirm-Action '是否自动修复可修复项？（会改写端口/客户端配置/防火墙）')) { return }
    Invoke-HealthCheck -AutoFix | Out-Null
    Pause-Screen
}

# ============================================================
# 备份 / 恢复
# ============================================================
function Get-BackupRoot { return (Join-Path $script:ToolDir 'backups') }

function Remove-OldBackups {
    param([int]$Keep = 10)
    $d = Get-BackupRoot
    if (-not (Test-Path -LiteralPath $d)) { return }
    $files = @(Get-ChildItem -LiteralPath $d -Filter 'backup-*.zip' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
    if ($files.Count -le $Keep) { return }
    $files | Select-Object -Skip $Keep | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
}

function New-Backup {
    param([string]$Reason = '手动')

    $root = Get-BackupRoot
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $tmp = Join-Path $env:TEMP ('fikabak_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null

    try {
        $prof = Join-Path $script:RuntimeDir 'user\profiles'
        if (Test-Path -LiteralPath $prof) {
            $pd = Join-Path $tmp 'profiles'
            New-Item -ItemType Directory -Path $pd -Force | Out-Null
            Get-ChildItem -LiteralPath $prof -File -Filter '*.json' -ErrorAction SilentlyContinue | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination $pd -Force
            }
        }

        $cfgDir = Join-Path $tmp 'configs'
        New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null
        $pairs = @(
            @{ Src = (Get-FikaServerConfigPath); Dst = 'fika.jsonc' },
            @{ Src = (Get-SptHttpPath); Dst = 'http.json' },
            @{ Src = (Get-FikaClientCfgPath); Dst = 'com.fika.core.cfg' },
            @{ Src = (Get-LauncherSettingsPath); Dst = 'LauncherSettings.json' }
        )
        foreach ($pp in $pairs) {
            if (Test-Path -LiteralPath $pp.Src) { Copy-Item -LiteralPath $pp.Src -Destination (Join-Path $cfgDir $pp.Dst) -Force }
        }

        $v = Get-LocalVersionInfo
        $manifest = @(
            '备份时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),
            '原因: ' + $Reason,
            'SPT: ' + $v.SPT,
            'EFT: ' + $v.EFT,
            'Fika 客户端: ' + $v.FikaCore,
            'Fika 服务端: ' + $v.FikaServer,
            'Headless: ' + $v.FikaHeadless
        )
        [System.IO.File]::WriteAllLines((Join-Path $tmp 'manifest.txt'), $manifest, (New-Object System.Text.UTF8Encoding($true)))

        $zip = Join-Path $root ('backup-' + $stamp + '.zip')
        Compress-Archive -Path (Join-Path $tmp '*') -DestinationPath $zip -Force
        Remove-OldBackups -Keep 10

        return [pscustomobject]@{ Ok = $true; Path = $zip; Message = ('备份完成：' + (Split-Path $zip -Leaf)) }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Path = ''; Message = ('备份失败：' + $_.Exception.Message) }
    }
    finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Restore-Backup {
    param([string]$ZipPath)

    if (-not (Test-Path -LiteralPath $ZipPath)) { return [pscustomobject]@{ Ok = $false; Message = '备份文件不存在。' } }

    $tmp = Join-Path $env:TEMP ('fikarestore_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        Expand-Archive -LiteralPath $ZipPath -DestinationPath $tmp -Force

        $profSrc = Join-Path $tmp 'profiles'
        if (Test-Path -LiteralPath $profSrc) {
            $profDst = Join-Path $script:RuntimeDir 'user\profiles'
            if (-not (Test-Path -LiteralPath $profDst)) { New-Item -ItemType Directory -Path $profDst -Force | Out-Null }
            Get-ChildItem -LiteralPath $profSrc -File -Filter '*.json' | ForEach-Object {
                Copy-Item -LiteralPath $_.FullName -Destination $profDst -Force
            }
        }

        $cfgDir = Join-Path $tmp 'configs'
        $map = @(
            @{ Src = 'fika.jsonc'; Dst = (Get-FikaServerConfigPath) },
            @{ Src = 'http.json'; Dst = (Get-SptHttpPath) },
            @{ Src = 'com.fika.core.cfg'; Dst = (Get-FikaClientCfgPath) },
            @{ Src = 'LauncherSettings.json'; Dst = (Get-LauncherSettingsPath) }
        )
        foreach ($m in $map) {
            $s = Join-Path $cfgDir $m.Src
            if (Test-Path -LiteralPath $s) { Copy-Item -LiteralPath $s -Destination $m.Dst -Force }
        }

        return [pscustomobject]@{ Ok = $true; Message = '恢复完成。请重启服务端和游戏。' }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Message = ('恢复失败：' + $_.Exception.Message) }
    }
    finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Show-BackupMenu {
    while ($true) {
        Clear-Screen
        Write-Bar '备份 / 恢复'
        Write-Host ('  备份目录：' + (Get-BackupRoot)) -ForegroundColor DarkGray
        $files = @(Get-ChildItem -LiteralPath (Get-BackupRoot) -Filter 'backup-*.zip' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        Write-Host ('  已有备份：' + $files.Count + ' 份') -ForegroundColor White
        Write-Host ''
        Write-Item '1' '立即备份（存档 + 配置）'
        Write-Item '2' '从备份恢复'
        Write-Item '3' '查看备份列表'
        Write-Item '0' '返回主菜单'
        $c = Read-Choice '请选择'
        switch ($c) {
            '1' {
                $r = New-Backup -Reason '手动'
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '2' {
                if ($files.Count -eq 0) { Write-Host '  没有可用备份。' -ForegroundColor Yellow; Pause-Screen; continue }
                Write-Host ''
                for ($i = 0; $i -lt $files.Count; $i++) {
                    Write-Host ('    [' + ($i + 1) + '] ' + $files[$i].Name + '  ' + $files[$i].LastWriteTime.ToString('yyyy-MM-dd HH:mm')) -ForegroundColor Gray
                }
                $pick = Read-Choice '输入备份序号（回车取消）'
                $idx = 0
                if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt $files.Count) { continue }
                $target = $files[$idx - 1]
                if (-not (Confirm-Action ('确认恢复 ' + $target.Name + '？当前配置会先自动备份。'))) { continue }
                $pre = New-Backup -Reason '恢复前自动备份'
                if ($pre.Ok) { Write-Host ('  [OK] ' + $pre.Message) -ForegroundColor Green }
                $sr = Stop-SptServerProcess
                Write-Host ('  ' + $sr.Message) -ForegroundColor DarkGray
                $r = Restore-Backup -ZipPath $target.FullName
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '3' {
                Write-Host ''
                if ($files.Count -eq 0) { Write-Host '  暂无备份。' -ForegroundColor DarkGray }
                foreach ($f in $files) {
                    Write-Host ('    ' + $f.Name + '  ' + [math]::Round($f.Length / 1KB, 1) + ' KB  ' + $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')) -ForegroundColor Gray
                }
                Pause-Screen
            }
            '0' { return }
            default { Start-Sleep -Milliseconds 300 }
        }
    }
}

# ============================================================
# Mod 清单
# ============================================================
function Get-ModInventory {
    $items = @()

    $pluginRoot = Join-Path $script:RootDir 'BepInEx\plugins'
    if (Test-Path -LiteralPath $pluginRoot) {
        $files = @(Get-ChildItem -LiteralPath $pluginRoot -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '\.dll(\.disabled)?$' } | Sort-Object FullName)
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($pluginRoot.Length).TrimStart('\')
            $enabled = -not ($f.Name -like '*.disabled')
            $ver = ''
            try { $ver = [string](Get-Item -LiteralPath $f.FullName).VersionInfo.FileVersion } catch { }
            $crc = ''
            try { $crc = Get-FileCrc32 -Path $f.FullName } catch { }
            $items += [pscustomobject]@{ Type = 'client'; Rel = $rel; Version = $ver; Crc = $crc; Enabled = $enabled }
        }
    }

    $modRoot = Join-Path $script:RuntimeDir 'user\mods'
    if (Test-Path -LiteralPath $modRoot) {
        foreach ($d in @(Get-ChildItem -LiteralPath $modRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name)) {
            $enabled = -not ($d.Name -like '*.disabled')
            $ver = ''
            $pj = Get-ChildItem -LiteralPath $d.FullName -Filter 'package.json' -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($pj) {
                try { $ver = [string](Get-Content -LiteralPath $pj.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).version } catch { }
            }
            if (-not $ver) {
                $dll = Get-ChildItem -LiteralPath $d.FullName -Filter '*.dll' -File -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($dll) { try { $ver = [string](Get-Item -LiteralPath $dll.FullName).VersionInfo.FileVersion } catch { } }
            }
            $items += [pscustomobject]@{ Type = 'server'; Rel = ('user\mods\' + $d.Name); Version = $ver; Crc = ''; Enabled = $enabled }
        }
    }

    return $items
}

function Export-ModList {
    Clear-Screen
    Write-Bar 'Mod 清单导出'
    Write-Host '  正在计算 CRC32，插件较多时需要几十秒...' -ForegroundColor DarkGray

    try {
        $items = @(Get-ModInventory)
    }
    catch {
        Write-Host ('  读取失败：' + $_.Exception.Message) -ForegroundColor Red
        Pause-Screen
        return
    }

    $client = @($items | Where-Object { $_.Type -eq 'client' })
    $server = @($items | Where-Object { $_.Type -eq 'server' })
    $v = Get-LocalVersionInfo

    $lines = @()
    $lines += '# Fika Mod 清单 v1'
    $lines += '# 生成时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    $lines += '# 环境: SPT ' + $v.SPT + ' / EFT ' + $v.EFT + ' / Fika ' + $v.FikaCore
    $lines += '# 格式: 类型<TAB>路径<TAB>版本<TAB>CRC32<TAB>状态'
    foreach ($i in $client) {
        $lines += ('client' + "`t" + $i.Rel + "`t" + $i.Version + "`t" + $i.Crc + "`t" + $(if ($i.Enabled) { '启用' } else { '禁用' }))
    }
    foreach ($i in $server) {
        $lines += ('server' + "`t" + $i.Rel + "`t" + $i.Version + "`t-" + "`t" + $(if ($i.Enabled) { '启用' } else { '禁用' }))
    }

    $path = Join-Path $script:ToolDir 'Mod清单.txt'
    try {
        [System.IO.File]::WriteAllLines($path, $lines, (New-Object System.Text.UTF8Encoding($true)))
    }
    catch {
        Write-Host ('  写入失败：' + $_.Exception.Message) -ForegroundColor Red
        Pause-Screen
        return
    }

    Write-Host ''
    Write-Host ('  [OK] 已生成：' + $path) -ForegroundColor Green
    Write-Host ('  客户端插件 ' + $client.Count + ' 个，服务端 Mod ' + $server.Count + ' 个') -ForegroundColor White
    Write-Host ''
    Write-Host '  把这个文件发给队友，队友运行 Fika客户端配置.exe → 一键体检 时自动比对。' -ForegroundColor Yellow
    Write-Host '  注意：队友的其他 Mod 必须与你完全一致，CRC32 不同会被 Fika 拒绝。' -ForegroundColor Gray
    Pause-Screen
}

# ============================================================
# 本地版本信息
# ============================================================
function Get-LocalVersionInfo {
    $o = [ordered]@{ SPT = '未知'; EFT = '未知'; FikaServer = '未安装'; FikaCore = '未安装'; FikaHeadless = '未安装' }
    try { $o.SPT = [string](Get-Item -LiteralPath (Join-Path $script:RuntimeDir 'SPT.Server.dll')).VersionInfo.FileVersion } catch { }
    try { $o.EFT = [string](Get-Item -LiteralPath (Join-Path $script:RootDir 'EscapeFromTarkov.exe')).VersionInfo.FileVersion } catch { }
    try { $o.FikaServer = [string](Get-Item -LiteralPath (Join-Path $script:RuntimeDir 'user\mods\fika-server\FikaServer.dll')).VersionInfo.FileVersion } catch { }
    try { $o.FikaCore = [string](Get-Item -LiteralPath (Join-Path $script:RootDir 'BepInEx\plugins\Fika\Fika.Core.dll')).VersionInfo.FileVersion } catch { }
    try { $o.FikaHeadless = [string](Get-Item -LiteralPath (Join-Path $script:RootDir 'BepInEx\plugins\Fika\Fika.Headless.dll')).VersionInfo.FileVersion } catch { }
    return [pscustomobject]$o
}

# ============================================================
# Headless 客户端
# ============================================================
function Get-HeadlessProfiles {
    $dir = Join-Path $script:RuntimeDir 'user\profiles'
    $list = @()
    if (-not (Test-Path -LiteralPath $dir)) { return $list }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try {
            $j = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            $u = [string]$j.info.username
            if ($u -like 'headless_*') {
                $list += [pscustomobject]@{ Id = [string]$j.info.id; User = $u }
            }
        }
        catch { }
    }
    return $list
}

function Sync-HeadlessConfig {
    $sp = Get-FikaServerConfigPath
    if (-not (Test-Path -LiteralPath $sp)) { return [pscustomobject]@{ Ok = $false; Message = '找不到 fika.jsonc。' } }
    try {
        $cfg = Read-JsonFile -Path $sp
        $port = [int]$cfg.server.SPT.http.port
        if ($port -le 0) { return [pscustomobject]@{ Ok = $false; Message = 'fika.jsonc 端口无效。' } }
        $want = 'https://127.0.0.1:' + $port
        $old = ''
        try { $old = [string]$cfg.headless.scripts.forceIp } catch { }
        if ($old -eq $want) { return [pscustomobject]@{ Ok = $true; Message = ('Headless forceIp 已是 ' + $want) } }
        $cfg.headless.scripts.forceIp = $want
        Save-JsonFile -Path $sp -Object $cfg
        return [pscustomobject]@{ Ok = $true; Message = ('Headless forceIp：' + $old + ' -> ' + $want) }
    }
    catch { return [pscustomobject]@{ Ok = $false; Message = ('修改失败：' + $_.Exception.Message) } }
}

function Show-HeadlessMenu {
    while ($true) {
        Clear-Screen
        Write-Bar 'Headless 客户端'
        $profiles = @(Get-HeadlessProfiles)
        Write-Host ('  无头存档：' + $profiles.Count + ' 个') -ForegroundColor White
        foreach ($p in $profiles) { Write-Host ('    ' + $p.User) -ForegroundColor Gray }

        $fp = ''
        try { $fp = [string](Read-JsonFile -Path (Get-FikaServerConfigPath)).headless.scripts.forceIp } catch { }
        Write-Host ('  forceIp  ：' + $fp) -ForegroundColor Gray
        Write-Host ''
        Write-Host '  说明：Headless 不能直接双击启动，需要启动器里选择 headless_ 开头的存档进游戏。' -ForegroundColor DarkGray
        Write-Host ''
        Write-Item '1' '修正 forceIp + 启动服务端 + 打开启动器'
        Write-Item '2' '仅修正 forceIp'
        Write-Item '0' '返回主菜单'
        $c = Read-Choice '请选择'
        switch ($c) {
            '1' {
                $r = Sync-HeadlessConfig
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                if (-not $r.Ok) { Pause-Screen; continue }
                $s = Start-SptServerProcess
                Write-Host ('  ' + $s.Message) -ForegroundColor $(if ($s.Ok) { 'Green' } else { 'Red' })
                $l = Start-SptLauncher
                Write-Host ('  ' + $l.Message) -ForegroundColor $(if ($l.Ok) { 'Green' } else { 'Red' })
                if ($profiles.Count -gt 0) {
                    Write-Host ''
                    Write-Host ('  请在启动器里选择存档：' + $profiles[0].User) -ForegroundColor Yellow
                }
                else {
                    Write-Host '  未找到 headless_ 开头的存档，请先在启动器里创建一个。' -ForegroundColor Yellow
                }
                Pause-Screen
            }
            '2' {
                $r = Sync-HeadlessConfig
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '0' { return }
            default { Start-Sleep -Milliseconds 300 }
        }
    }
}

# ============================================================
# 守护 / 开机自启
# ============================================================
function Get-AutoStartPath { return (Join-Path (Get-FrpDir) 'autostart.json') }

function Read-AutoStartConfig {
    $p = Get-AutoStartPath
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Read-JsonFile -Path $p) } catch { return $null }
}

function Save-AutoStartConfig {
    param([int[]]$TunnelIds, [int]$TcpPort, [int]$UdpPort, [string]$HostName)

    $dir = Get-FrpDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $cur = Read-AutoStartConfig
    $enabled = $false
    if ($cur -and $cur.PSObject.Properties.Name -contains 'Enabled') { $enabled = [bool]$cur.Enabled }

    $obj = [pscustomobject]@{
        Enabled   = $enabled
        TunnelIds = @($TunnelIds)
        TcpPort   = $TcpPort
        UdpPort   = $UdpPort
        Host      = $HostName
        UpdatedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }
    Save-JsonFile -Path (Get-AutoStartPath) -Object $obj
}

function Set-AutoStartEnabled {
    param([bool]$Enabled)
    $cfg = Read-AutoStartConfig
    if (-not $cfg) { return $false }
    $cfg | Add-Member -NotePropertyName Enabled -NotePropertyValue $Enabled -Force
    Save-JsonFile -Path (Get-AutoStartPath) -Object $cfg
    return $true
}

function Get-AutoStartShortcutPath {
    return (Join-Path ([Environment]::GetFolderPath('Startup')) 'Fika联机助手.lnk')
}

function Get-SelfLauncher {
    $selfExe = ''
    try { $selfExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
    $leaf = ''
    if ($selfExe) { $leaf = Split-Path $selfExe -Leaf }
    if ($selfExe -and $leaf -notmatch '^(powershell|pwsh)(\.exe)?$') {
        return [pscustomobject]@{ File = $selfExe; Args = '-AutoOnline -Watch'; WorkDir = $script:ToolDir }
    }
    $scriptPath = $PSCommandPath
    return [pscustomobject]@{
        File    = 'powershell.exe'
        Args    = ('-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '" -AutoOnline -Watch')
        WorkDir = $script:ToolDir
    }
}

function Install-AutoStart {
    $cfg = Read-AutoStartConfig
    if (-not $cfg -or -not $cfg.TunnelIds -or @($cfg.TunnelIds).Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Message = '还没有隧道记录，请先执行一次「一键联机」。' }
    }
    try {
        $self = Get-SelfLauncher
        $lnk = Get-AutoStartShortcutPath
        $ws = New-Object -ComObject WScript.Shell
        $s = $ws.CreateShortcut($lnk)
        $s.TargetPath = $self.File
        $s.Arguments = $self.Args
        $s.WorkingDirectory = $self.WorkDir
        $s.WindowStyle = 7
        $s.Description = 'Fika 联机助手开机自启'
        $s.Save()
        $null = Set-AutoStartEnabled -Enabled $true
        return [pscustomobject]@{ Ok = $true; Message = ('已开启开机自启：' + $lnk) }
    }
    catch { return [pscustomobject]@{ Ok = $false; Message = ('创建快捷方式失败：' + $_.Exception.Message) } }
}

function Remove-AutoStart {
    try {
        $lnk = Get-AutoStartShortcutPath
        if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force }
        $null = Set-AutoStartEnabled -Enabled $false
        return [pscustomobject]@{ Ok = $true; Message = '已关闭开机自启。' }
    }
    catch { return [pscustomobject]@{ Ok = $false; Message = ('关闭失败：' + $_.Exception.Message) } }
}

function Start-DaemonProcess {
    $cfg = Read-AutoStartConfig
    if (-not $cfg -or -not $cfg.TunnelIds) {
        return [pscustomobject]@{ Ok = $false; Message = '还没有隧道记录，请先执行一次「一键联机」。' }
    }
    try {
        $self = Get-SelfLauncher
        Start-Process -FilePath $self.File -ArgumentList $self.Args -WorkingDirectory $self.WorkDir -WindowStyle Minimized
        return [pscustomobject]@{ Ok = $true; Message = '守护已启动（最小化窗口，关掉就停止守护）。' }
    }
    catch { return [pscustomobject]@{ Ok = $false; Message = ('启动失败：' + $_.Exception.Message) } }
}

function Invoke-WatchLoop {
    $cfg = Read-AutoStartConfig
    if (-not $cfg -or -not $cfg.TunnelIds) { return }
    $ids = @($cfg.TunnelIds | ForEach-Object { [int]$_ })
    $log = Join-Path (Get-FrpDir) 'autostart.log'

    while ($true) {
        $notes = @()
        try {
            if (@(Get-FrpProcesses).Count -eq 0) {
                $r = Start-FrpTunnels -TunnelIds $ids
                $notes += ('frpc ' + $r.Message)
            }
            if (-not (Get-Process -Name 'SPT.Server' -ErrorAction SilentlyContinue)) {
                $s = Start-SptServerProcess
                $notes += ('server ' + $s.Message)
            }
        }
        catch { $notes += ('异常 ' + $_.Exception.Message) }

        if ($notes.Count -gt 0) {
            $line = '[' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '] ' + ($notes -join '；')
            Add-Content -LiteralPath $log -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
            Write-Host $line -ForegroundColor DarkYellow
        }
        Start-Sleep -Seconds 60
    }
}

function Invoke-AutoOnline {
    param([switch]$WatchMode)

    $cfg = Read-AutoStartConfig
    if (-not $cfg -or -not $cfg.TunnelIds) { return }

    $ids = @($cfg.TunnelIds | ForEach-Object { [int]$_ })

    for ($i = 0; $i -lt 5; $i++) {
        if (Test-Path -LiteralPath (Get-FrpExePath)) { break }
        $r = Ensure-FrpcExe
        if ($r.Ok) { break }
        Start-Sleep -Seconds 20
    }

    if (@(Get-FrpProcesses).Count -eq 0) { $null = Start-FrpTunnels -TunnelIds $ids }
    $null = Start-SptServerProcess

    if ($WatchMode) { Invoke-WatchLoop }
}

function Show-DaemonMenu {
    while ($true) {
        Clear-Screen
        Write-Bar '守护 / 开机自启'
        $cfg = Read-AutoStartConfig
        $enabled = $false
        $ids = @()
        if ($cfg) {
            if ($cfg.PSObject.Properties.Name -contains 'Enabled') { $enabled = [bool]$cfg.Enabled }
            if ($cfg.TunnelIds) { $ids = @($cfg.TunnelIds) }
        }
        $lnk = Get-AutoStartShortcutPath
        Write-Host ('  开机自启 : ' + $(if ($enabled -and (Test-Path -LiteralPath $lnk)) { '已开启' } else { '未开启' })) -ForegroundColor $(if ($enabled) { 'Green' } else { 'DarkGray' })
        Write-Host ('  隧道记录 : ' + $(if ($ids.Count -gt 0) { ($ids -join ',') } else { '无（先执行一次一键联机）' })) -ForegroundColor Gray
        Write-Host ('  frpc     : ' + $(if (@(Get-FrpProcesses).Count -gt 0) { '运行中' } else { '未运行' })) -ForegroundColor Gray
        Write-Host ('  服务端   : ' + $(if (Get-Process -Name 'SPT.Server' -ErrorAction SilentlyContinue) { '运行中' } else { '未运行' })) -ForegroundColor Gray
        Write-Host ''
        Write-Item '1' '立即启动守护（本次，掉线自动重连）'
        Write-Item '2' '开启开机自启'
        Write-Item '3' '关闭开机自启'
        Write-Item '4' '查看守护日志'
        Write-Item '0' '返回主菜单'
        $c = Read-Choice '请选择'
        switch ($c) {
            '1' {
                $r = Start-DaemonProcess
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '2' {
                $r = Install-AutoStart
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '3' {
                $r = Remove-AutoStart
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '4' {
                $log = Join-Path (Get-FrpDir) 'autostart.log'
                Write-Host ''
                if (Test-Path -LiteralPath $log) {
                    foreach ($l in @(Get-Content -LiteralPath $log -Tail 20 -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                        Write-Host ('    ' + $l) -ForegroundColor Gray
                    }
                }
                else { Write-Host '  暂无日志。' -ForegroundColor DarkGray }
                Pause-Screen
            }
            '0' { return }
            default { Start-Sleep -Milliseconds 300 }
        }
    }
}

# ============================================================
# 日志排错包
# ============================================================
function Export-LogBundle {
    Clear-Screen
    Write-Bar '日志排错包'

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $tmp = Join-Path $env:TEMP ('fikalog_' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null

    $copied = 0
    $copyFile = {
        param([string]$Src, [string]$Dst)
        if (-not (Test-Path -LiteralPath $Src)) { return }
        $dir = Split-Path $Dst -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        Copy-Item -LiteralPath $Src -Destination $Dst -Force
        $script:LogCopied++
    }

    $script:LogCopied = 0

    try {
        & $copyFile (Join-Path $script:RootDir 'BepInEx\LogOutput.log') (Join-Path $tmp 'client\BepInEx-LogOutput.log')
        & $copyFile (Join-Path $script:RootDir 'BepInEx\config\com.fika.core.cfg') (Join-Path $tmp 'config\com.fika.core.cfg')
        & $copyFile (Join-Path $script:ToolDir 'Fika联机助手.error.log') (Join-Path $tmp 'tool\error.log')
        & $copyFile (Get-FrpLogPath) (Join-Path $tmp 'frp\frpc.log')
        & $copyFile (Get-FrpErrPath) (Join-Path $tmp 'frp\frpc.err.log')
        & $copyFile (Join-Path (Get-FrpDir) 'autostart.log') (Join-Path $tmp 'frp\autostart.log')

        $playerLog = Join-Path $env:LOCALAPPDATA 'Low\Battlestate Games\EscapeFromTarkov\Player.log'
        & $copyFile $playerLog (Join-Path $tmp 'client\Player.log')

        $serverLogs = Join-Path $script:RuntimeDir 'user\logs'
        if (Test-Path -LiteralPath $serverLogs) {
            $dst = Join-Path $tmp 'server-logs'
            New-Item -ItemType Directory -Path $dst -Force | Out-Null
            Get-ChildItem -LiteralPath $serverLogs -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
                $rel = $_.FullName.Substring($serverLogs.Length).TrimStart('\')
                $d = Join-Path $dst (Split-Path $rel -Parent)
                if ($d -and -not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
                Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $dst $rel) -Force
                $script:LogCopied++
            }
        }

        $v = Get-LocalVersionInfo
        $info = @(
            '生成时间: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),
            'SPT 根目录: ' + $script:RootDir,
            'SPT: ' + $v.SPT,
            'EFT: ' + $v.EFT,
            'Fika 客户端: ' + $v.FikaCore,
            'Fika 服务端: ' + $v.FikaServer,
            'Headless: ' + $v.FikaHeadless,
            '操作系统: ' + [Environment]::OSVersion.VersionString,
            'PowerShell: ' + $PSVersionTable.PSVersion.ToString(),
            '管理员: ' + (Test-IsAdmin)
        )
        [System.IO.File]::WriteAllLines((Join-Path $tmp 'system.txt'), $info, (New-Object System.Text.UTF8Encoding($true)))

        $zip = Join-Path $script:ToolDir ('排错包-' + $stamp + '.zip')
        Compress-Archive -Path (Join-Path $tmp '*') -DestinationPath $zip -Force

        Write-Host ''
        Write-Host ('  [OK] 已生成：' + $zip) -ForegroundColor Green
        Write-Host ('  包含 ' + $script:LogCopied + ' 个日志/配置文件') -ForegroundColor White
        Write-Host ''
        Write-Host '  出现问题时把这个 zip 发给房主，能快速定位。' -ForegroundColor Gray
    }
    catch {
        Write-Host ('  [失败] ' + $_.Exception.Message) -ForegroundColor Red
    }
    finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    Pause-Screen
}

# ============================================================
# 版本检查
# ============================================================
function Normalize-Version {
    param([string]$Version)
    $s = ([string]$Version).Trim()
    if (-not $s) { return '' }
    while ($s -match '\.0$') { $s = $s.Substring(0, $s.Length - 2) }
    return $s
}

function Show-VersionCheck {
    Clear-Screen
    Write-Bar '版本检查'

    $v = Get-LocalVersionInfo
    $need = ''
    $core = Join-Path $script:RuntimeDir 'SPT_Data\configs\core.json'
    if (Test-Path -LiteralPath $core) {
        try { $need = [string](Read-JsonFile -Path $core).compatibleTarkovVersion } catch { }
    }

    Write-Host ('  本机 EFT      : ' + $v.EFT + $(if ($need) { '（SPT 要求 ' + $need + '）' } else { '' })) -ForegroundColor $(if ($need -and $v.EFT -ne $need) { 'Yellow' } else { 'White' })
    Write-Host ('  本机 SPT      : ' + $v.SPT) -ForegroundColor White
    Write-Host ('  Fika 客户端   : ' + $v.FikaCore) -ForegroundColor White
    Write-Host ('  Fika 服务端   : ' + $v.FikaServer) -ForegroundColor White
    Write-Host ('  Fika Headless : ' + $v.FikaHeadless) -ForegroundColor White

    Write-Host ''
    Write-Host '  正在查询 sp-mod 最新版本...' -ForegroundColor DarkGray

    $r = Get-SpModList -NameFilter 'Fika'
    if (-not $r.Ok) {
        Write-Host ('  查询失败：' + $r.Message) -ForegroundColor Yellow
        Pause-Screen
        return
    }

    $candidates = @($r.Data | Where-Object { $_.Name -match 'Fika' } | Select-Object -First 3)
    if ($candidates.Count -eq 0) {
        Write-Host '  sp-mod 上没有找到 Fika。' -ForegroundColor Yellow
        Pause-Screen
        return
    }

    foreach ($m in $candidates) {
        $vr = Get-SpModVersions -ModId $m.Id
        if (-not $vr.Ok -or @($vr.Data).Count -eq 0) { continue }
        $latest = @($vr.Data | Sort-Object Published -Descending)[0]
        $same = ''
        if ($m.Name -eq 'Fika') {
            $same = $(if ((Normalize-Version $v.FikaCore) -eq (Normalize-Version $latest.Version)) { '（已是最新）' } else { '（可更新）' })
        }
        Write-Host ('  ' + $m.Name.PadRight(22) + '最新 ' + $latest.Version.PadRight(12) + ' SPT ' + $latest.SptVersion + ' ' + $same) -ForegroundColor $(if ($same -eq '（可更新）') { 'Yellow' } else { 'Green' })
    }

    Write-Host ''
    Write-Host '  提示：只在房主和队友都愿意升级时才更新，版本必须双方一致。' -ForegroundColor Gray
    Pause-Screen
}

# ============================================================
# 关于
# ============================================================
function Show-About {
    Clear-Screen
    Write-Bar '关于'
    $v = Get-LocalVersionInfo

    Write-Host '  Fika 联机助手 - 服务端配置' -ForegroundColor Cyan
    Write-Host ('  版本     : v' + $script:ToolVersion)
    Write-Host '  作者     : Fika 联机助手' -ForegroundColor Yellow
    Write-Host ''
    Write-Host ('  Fika     : 客户端 ' + $v.FikaCore + ' / 服务端 ' + $v.FikaServer)
    Write-Host ('  Headless : ' + $v.FikaHeadless)
    Write-Host ''
    Write-Host ('  SPT 目录 : ' + $script:RootDir) -ForegroundColor DarkGray
    Write-Host ('  工具目录 : ' + $script:ToolDir) -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  仅供朋友之间联机使用，请勿商用。' -ForegroundColor DarkGray
    Pause-Screen
}

# ============================================================
# 主菜单
# ============================================================
function Show-MainMenu {
    Clear-Screen
    Write-Bar ('Fika 服务端配置 v' + $script:ToolVersion)

    $hasKey = [bool](Get-FrpAccessKey)
    $procs = @(Get-FrpProcesses)

    Write-Host ('  访问密钥 : ' + $(if ($hasKey) { '已配置' } else { '未配置' })) -ForegroundColor $(if ($hasKey) { 'White' } else { 'Red' })
    Write-Host ('  frpc     : ' + $(if (Test-Path -LiteralPath (Get-FrpExePath)) { '已就绪' } else { '未下载' })) -ForegroundColor White
    Write-Host ('  运行状态 : ' + $(if ($procs.Count -gt 0) { '穿透运行中 (PID ' + $procs[0].Id + ')' } else { '穿透未运行' })) -ForegroundColor $(if ($procs.Count -gt 0) { 'Green' } else { 'DarkGray' })

    $srv = @(Get-Process -Name 'SPT.Server' -ErrorAction SilentlyContinue)
    Write-Host ('  服务端   : ' + $(if ($srv.Count -gt 0) { '运行中 (PID ' + $srv[0].Id + ')' } else { '未运行' })) -ForegroundColor $(if ($srv.Count -gt 0) { 'Green' } else { 'DarkGray' })

    $sp = Get-FikaServerConfigPath
    if (Test-Path -LiteralPath $sp) {
        try {
            $c = Read-JsonFile -Path $sp
            Write-Host ('  服务端   : ' + $c.server.SPT.http.backendIp + ':' + $c.server.SPT.http.port) -ForegroundColor White
        }
        catch { }
    }

    Write-Host ''
    Write-Item '1' '设置访问密钥'
    Write-Item '2' '一键联机（同步配置 + 启动双隧道 + 启动服务端）'
    Write-Item '3' '停止联机（仅关闭 frpc 穿透）'
    Write-Item '4' '查看当前配置'
    Write-Item '5' '诊断'
    Write-Item '6' '导出分享链接（给队友）'
    Write-Item '7' '关闭服务端'
    Write-Item '8' 'Mod 管理（搜索 / 安装 / 启停 / 删除）'
    Write-Item '9' '安装 / 修复 Fika 本体（客户端 + 服务端 + Headless）'
    Write-Item '10' '一键体检 / 自动修复'
    Write-Item '11' 'Mod 清单导出（给队友比对）'
    Write-Item '12' '备份 / 恢复（存档 + 配置）'
    Write-Item '13' 'Headless 客户端'
    Write-Item '14' '守护 / 开机自启'
    Write-Item '15' '日志排错包'
    Write-Item '16' '版本检查'
    Write-Item '17' '关于'
    Write-Item '0' '退出'
}

# ============================================================
# 入口
# ============================================================
$paths = Resolve-SptPaths -Hint $SptPath
if (-not $paths) {
    Write-Host ''
    Write-Host '未能定位 SPT 目录。' -ForegroundColor Red
    Write-Host '请把本程序放在 SPT 根目录或其子目录下，或用 -SptPath 指定。' -ForegroundColor Yellow
    Read-Host '按回车退出'
    exit 1
}

$script:RootDir = $paths.RootDir
$script:RuntimeDir = $paths.RuntimeDir

$script:ToolDir = $PSScriptRoot
try {
    $selfExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    $leaf = ''
    if ($selfExe) { $leaf = Split-Path $selfExe -Leaf }
    # 脚本模式下 MainModule 是 powershell.exe，此时应使用脚本所在目录
    if ($leaf -and $leaf -notmatch '^(powershell|pwsh)(\.exe)?$') {
        $script:ToolDir = Split-Path $selfExe -Parent
    }
}
catch { }
if (-not $script:ToolDir) { $script:ToolDir = (Get-Location).Path }

if ($InstallFika) {
    $r = Install-FikaPayload
    if ($r.Ok) {
        Write-Host ('[成功] ' + $r.Message) -ForegroundColor Green
        exit 0
    }
    Write-Host ('[失败] ' + $r.Message) -ForegroundColor Red
    exit 1
}

if ($AutoOnline) {
    Invoke-AutoOnline -WatchMode:$Watch
    exit 0
}

if ($SelfTest) {
    Write-Host '===== 自检 =====' -ForegroundColor Cyan
    Write-Host ('工具版本   : v' + $script:ToolVersion)
    Write-Host ('SPT 根目录 : ' + $script:RootDir)
    Write-Host ('工具目录   : ' + $script:ToolDir)
    Write-Host ('fika.jsonc : ' + $(if (Test-Path -LiteralPath (Get-FikaServerConfigPath)) { '存在' } else { '缺失' }))
    Write-Host ('客户端配置 : ' + $(if (Test-Path -LiteralPath (Get-FikaClientCfgPath)) { '存在' } else { '缺失' }))
    Write-Host ('访问密钥   : ' + $(if (Get-FrpAccessKey) { '已配置' } else { '未配置' }))
    Write-Host ('frpc       : ' + $(if (Test-Path -LiteralPath (Get-FrpExePath)) { '已就绪' } else { '未下载' }))
    Write-Host ('备份目录   : ' + (Get-BackupRoot))
    Write-Host '===== 结束 =====' -ForegroundColor Cyan
    exit 0
}

if ($Diagnose) {
    Invoke-Diagnose
    exit 0
}

if ($HealthCheck) {
    $ok = Invoke-HealthCheck
    if ($ok) { exit 0 }
    exit 1
}

while ($true) {
    Show-MainMenu
    $choice = Read-Choice '请选择'

    try {
        switch ($choice) {
            '1' { Edit-AccessKey }
            '2' { Invoke-Online }
            '3' {
                $r = Stop-FrpTunnels
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '4' { Show-CurrentConfig }
            '5' { Invoke-Diagnose }
            '6' { Export-ShareLink }
            '7' {
                $r = Stop-SptServerProcess
                Write-Host ('  ' + $r.Message) -ForegroundColor $(if ($r.Ok) { 'Green' } else { 'Red' })
                Pause-Screen
            }
            '8' { Show-ModManager }
            '9' { Show-InstallFika }
            '10' { Show-HealthCheck }
            '11' { Export-ModList }
            '12' { Show-BackupMenu }
            '13' { Show-HeadlessMenu }
            '14' { Show-DaemonMenu }
            '15' { Export-LogBundle }
            '16' { Show-VersionCheck }
            '17' { Show-About }
            '0' { return }
            default {
                Write-Host '  无效选项。' -ForegroundColor Red
                Start-Sleep -Seconds 1
            }
        }
    }
    catch {
        $log = Write-ErrorLog -ErrorRecord $_
        Write-Host ''
        Write-Host ('  出错：' + $_.Exception.Message) -ForegroundColor Red
        if ($log) { Write-Host ('  日志：' + $log) -ForegroundColor DarkGray }
        Pause-Screen
    }
}
