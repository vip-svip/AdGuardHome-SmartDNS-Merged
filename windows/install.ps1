#requires -RunAsAdministrator
<#
  AdGuardHome + dnsjson —— Windows 版一键部署

  做的事：
    1. 把 exe / yaml / rules 拷到 C:\ProgramData\AGHMerged
    2. 注册计划任务 AGHMerged-DNS（SYSTEM，开机触发），跑 daemon.ps1
    3. 立刻拉起 dnsjson + AdGuardHome
    4. 把活动网卡的 IPv4 DNS 指到 127.0.0.1，原值备份到 dns-backup.json
    5. 刷 DNS 缓存并验证

  卸载：同目录下 uninstall.ps1
#>

$ErrorActionPreference = 'Stop'

$Src  = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = 'C:\ProgramData\AGHMerged'
$TaskName = 'AGHMerged-DNS'

function Step($msg) { Write-Host "[*] $msg" -ForegroundColor Cyan }
function Ok($msg)   { Write-Host "[+] $msg" -ForegroundColor Green }
function Warn($msg) { Write-Host "[!] $msg" -ForegroundColor Yellow }

# ---------- 0. 前置检查 ----------
Step '检查运行环境'

# 计划任务固定用系统自带的 powershell.exe：
#   - 路径永远存在，不随当前会话的 pwsh 安装位置变化
#   - 本目录的 .ps1 全部保存为 UTF-8 with BOM，5.1 读中文注释不会乱码
$psExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
if (-not (Test-Path -LiteralPath $psExe)) {
    $psExe = 'powershell.exe'
}


foreach ($f in 'AdGuardHome.exe', 'dnsjson.exe', 'AdGuardHome.yaml') {
    if (-not (Test-Path -LiteralPath (Join-Path $Src $f))) {
        throw "安装包不完整，缺少 $f（应和本脚本同目录）"
    }
}

# 53 端口被占就直接退出，否则装完也起不来
$occupied = Get-NetTCPConnection -LocalPort 53 -State Listen -ErrorAction SilentlyContinue
if ($occupied) {
    $pid53 = ($occupied | Select-Object -First 1).OwningProcess
    $name53 = (Get-Process -Id $pid53 -ErrorAction SilentlyContinue).ProcessName
    throw "53 端口已被占用（PID $pid53 / $name53），先停掉再装。"
}
Ok '53 端口可用'

# ---------- 1. 部署文件 ----------
Step "部署到 $Root"
New-Item -ItemType Directory -Force -Path $Root | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Root 'rules') | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $Root 'logs') | Out-Null

# 老配置备份一份，便于回滚
$oldYaml = Join-Path $Root 'AdGuardHome.yaml'
if (Test-Path -LiteralPath $oldYaml) {
    Copy-Item -LiteralPath $oldYaml -Destination (Join-Path $Root ('AdGuardHome.yaml.bak.' + (Get-Date -Format 'yyyyMMddHHmmss'))) -Force
}

Copy-Item -LiteralPath (Join-Path $Src 'AdGuardHome.exe') -Destination $Root -Force
Copy-Item -LiteralPath (Join-Path $Src 'dnsjson.exe')   -Destination $Root -Force

# yaml 里的 __RULES__ 换成实际路径（正斜杠，Go 在 Windows 上认）
$rulesDir = ((Join-Path $Root 'rules') -replace '\\', '/')
$yaml = Get-Content -LiteralPath (Join-Path $Src 'AdGuardHome.yaml') -Raw -Encoding UTF8
$yaml = $yaml -replace '__RULES__', $rulesDir
[IO.File]::WriteAllText((Join-Path $Root 'AdGuardHome.yaml'), $yaml, [Text.UTF8Encoding]::new($false))

# 规则集
$ruleSrc = Join-Path (Split-Path -Parent $Src) 'Adguardhome\rules'
if (Test-Path -LiteralPath $ruleSrc) {
    Copy-Item -Path (Join-Path $ruleSrc '*.txt') -Destination (Join-Path $Root 'rules') -Force
    Ok "规则集已拷入：$((Get-ChildItem (Join-Path $Root 'rules') -Filter *.txt).Count) 个"
} else {
    Warn "没找到 $ruleSrc，规则集为空（功能不受影响，只是没广告规则）"
}

Copy-Item -LiteralPath (Join-Path $Src 'daemon.ps1')  -Destination $Root -Force
Copy-Item -LiteralPath (Join-Path $Src 'uninstall.ps1') -Destination $Root -Force
Ok '文件就位'

# ---------- 1.5 SmartDNS（面板 6080，AGH 面板左侧那个入口）----------
$sdExe = Join-Path $Src 'smartdns.exe'
if (Test-Path -LiteralPath $sdExe) {
    Step '部署 SmartDNS（127.0.0.1:6053 / 面板 6080）'
    $sdDst = Join-Path $Root 'smartdns'
    New-Item -ItemType Directory -Force -Path $sdDst | Out-Null
    Copy-Item -LiteralPath $sdExe -Destination $sdDst -Force

    # 前端静态资源直接复用仓库里安卓版的 wwwroot，保证 UI 和手机版 1:1
    $webSrc = Join-Path (Split-Path -Parent $Src) 'Adguardhome\smartdns\usr\share\smartdns\wwwroot'
    if (Test-Path -LiteralPath $webSrc) {
        $webDst = Join-Path $sdDst 'wwwroot'
        if (Test-Path -LiteralPath $webDst) { Remove-Item -LiteralPath $webDst -Recurse -Force }
        Copy-Item -LiteralPath $webSrc -Destination $webDst -Recurse -Force
        $n = (Get-ChildItem -LiteralPath $webDst -Recurse -File -ErrorAction SilentlyContinue).Count
        Ok "面板资源已拷入：$n 个文件"

        # 侧栏「AdGuard Home」那一项在安卓那份构建产物里写死成
        # http://127.0.0.1:40251（某台 Android 设备随机分配的 AGH 端口）。
        # Windows 的 AGH 面板在 3000，原样拷过来点进去是个空端口。
        # 源文件不动（安卓那边端口没错），只在 Windows 侧拷完之后改写。
        $aghPanelPort = 3000
        $linkChunk = Join-Path $webDst '_next\static\chunks\c810cf60f955d2e8.js'
        if (Test-Path -LiteralPath $linkChunk) {
            $t = [IO.File]::ReadAllText($linkChunk, [Text.UTF8Encoding]::new($false))
            $patched = [regex]::Replace(
                $t,
                '(key:"adguardhome".{0,200}?href:"http://127\.0\.0\.1:)\d+',
                ('${1}' + $aghPanelPort))
            if ($patched -ne $t) {
                [IO.File]::WriteAllText($linkChunk, $patched, [Text.UTF8Encoding]::new($false))
                Ok "侧栏 AdGuard Home 链接已指向 127.0.0.1:$aghPanelPort"
            } else {
                Warn "侧栏 AGH 链接未匹配到，可能需要手动检查 $linkChunk"
            }
        }
    } else {
        Warn "没找到 $webSrc，6080 打开会是 404"
    }

    # 主配置：逐条对齐安卓侧 smartdns.conf 的应答/缓存策略
    # 已存在就不覆盖（用户可能在面板里改过）
    $conf = Join-Path $sdDst 'smartdns.conf'
    if (-not (Test-Path -LiteralPath $conf)) {
        @(
            '# SmartDNS 主配置（Windows 版）'
            '# 与安卓 /etc/smartdns/smartdns.conf 逐项对齐'
            'bind 127.0.0.1:6053'
            'conf-file ./servers.conf'
            ''
            '# 应答策略'
            '# 2026-12-04 实测：fastest-ip + tcp:443 会对每个候选 IP 做 TCP 握手测速，'
            '# 海外污染 IP 全部超时，单个域名要 1.5-1.9s，整批 p99=1851ms，'
            '# 浏览器 1-2s 超时就报「无法访问此网站」，重试命中缓存又「自己好了」。'
            '# 改 fastest-response（直接采用最先答复的上游）后同批域名 p99 降到 323ms 以下。'
            'response-mode fastest-response'
            'speed-check-mode tcp:443'
            'max-reply-ip-num 8'
            ''
            '# 缓存'
            'cache-size -1'
            'cache-mem-size 48m'
            ''
            '# TTL'
            'rr-ttl-min 30'
            'rr-ttl-max 86400'
            'rr-ttl-reply-max 300'
            ''
            '# AAAA / 双栈'
            '# 安卓侧写的是 force-AAAA-SOA yes（手机通常只有 IPv4，砍掉 AAAA 免得超时）；'
            '# 这台机器反过来——IPv4 的 TCP 在出口被定向丢弃，IPv6 完整放行，'
            '# 砍 AAAA 等于把唯一能走的路堵死，所以这里是 no。'
            'force-AAAA-SOA no'
            'dualstack-ip-selection no'
            ''
            '# 面板'
            'smartdns-ui.user=root'
            'smartdns-ui.password=root'
            'smartdns-log.level=info'
        ) | Set-Content -LiteralPath $conf -Encoding UTF8
    }

    # 上游：全部走国内 UDP 明文。
    # 2026-12-04 本机实测：
    #   223.5.5.5 / 223.6.6.6 / 119.29.29.29  UDP 53 → 23-29ms，成功率 4/4
    #   https://dns.alidns.com/dns-query      → 84-90ms（每次多一次 TLS 握手）
    #   https://doh.pub/dns-query             → 三次里一次 6.0s 超时，已剔除
    # smartdns 对 NXDOMAIN 要等所有上游答复，上游越多尾部越慢；
    # 3 个国内 UDP 是尾部延迟最低的组合。
    # （旧注释称"IPv4 TCP 在出口被定向丢弃"，已与当前实测不符，作废。）
    $srv = Join-Path $sdDst 'servers.conf'
    if (-not (Test-Path -LiteralPath $srv)) {
        @(
            '# 上游服务器，一行一个：server <ip:port> / server <ip>'
            '# 实测最优：3 个国内 UDP，尾部延迟最低'
            'server 223.5.5.5'
            'server 223.6.6.6'
            'server 119.29.29.29'
        ) | Set-Content -LiteralPath $srv -Encoding UTF8
    }

    # 直连可达映射表（隐私页「直连可达」开关读它）
    $reachSrc = Join-Path $Src 'reach.map'
    $reachDst = Join-Path $sdDst 'reach.map'
    if ((Test-Path -LiteralPath $reachSrc) -and -not (Test-Path -LiteralPath $reachDst)) {
        Copy-Item -LiteralPath $reachSrc -Destination $reachDst -Force
        Ok 'reach.map 已就位'
    }

    # 隐私开关默认值：前 8 个按安卓出厂打开，fuzz / reach 默认关
    $priv = Join-Path $sdDst 'privacy.conf'
    if (-not (Test-Path -LiteralPath $priv)) {
        @(
            '# 由 smartdns (Windows 版) 维护；一个开关一行'
            'dns=1'
            'vpn=1'
            'ip=1'
            'ntp=1'
            'dhcp=1'
            'smb=1'
            'tcp=1'
            'snmp=1'
            'fuzz=0'
            'reach=0'
        ) | Set-Content -LiteralPath $priv -Encoding UTF8
    }
    Ok 'SmartDNS 就位（DNS :6053 / Web :6080 / 隐私 :6081 / root:root）'
} else {
    Warn "没找到 smartdns.exe，跳过 SmartDNS（AGH 面板的 SmartDNS 按钮会打不开）"
}

# ---------- 2. 注册计划任务 ----------
Step "注册计划任务 $TaskName"
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue

$action = New-ScheduledTaskAction -Execute $psExe `
    -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $Root 'daemon.ps1') + '"') `
    -WorkingDirectory $Root
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew `
    -StartWhenAvailable

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings -Description 'AdGuardHome + dnsjson 本地 DNS，开机自启' | Out-Null
Ok '计划任务已注册（SYSTEM / 开机触发 / 无限时长）'

# ---------- 3. 立刻启动 ----------
Step '启动 DNS 服务'
& $psExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $Root 'daemon.ps1') -Once

$deadline = (Get-Date).AddSeconds(40)
$listening = $false
while ((Get-Date) -lt $deadline) {
    if (Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue) { $listening = $true; break }
    Start-Sleep -Seconds 1
}
if ($listening) { Ok 'AdGuardHome 已在 127.0.0.1:53 监听' }
else { Warn '40 秒内没等到 53 监听，看 C:\ProgramData\AGHMerged\logs\daemon-*.log' }

# ---------- 4. 接管网卡 DNS ----------
Step '接管网卡 DNS'
$backupFile = Join-Path $Root 'dns-backup.json'
$backup = @()

$adapters = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
    $_.Status -eq 'Up' -and
    -not $_.Virtual -and
    $_.InterfaceDescription -notmatch 'Hyper-V|WSL|VirtualBox|VMware|TAP-|Loopback|VPN|Tailscale|WireGuard'
}

foreach ($a in $adapters) {
    $v4 = (Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses
    $dhcp = (Get-NetIPInterface -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).Dhcp
    $backup += [pscustomobject]@{
        ifIndex = $a.ifIndex
        name    = $a.Name
        servers = @($v4)
        dhcp    = [string]$dhcp
    }
    try {
        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses '127.0.0.1' -ErrorAction Stop
        Ok ("{0} (if{1}) → 127.0.0.1，原值: {2}" -f $a.Name, $a.ifIndex, (($v4 -join ',') -replace '^$', '(自动)'))
    } catch {
        Warn ("{0} 设置失败: {1}" -f $a.Name, $_.Exception.Message)
    }
}

if ($backup.Count -gt 0) {
    $backup | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $backupFile -Encoding UTF8
    Ok "原 DNS 已备份到 $backupFile"
} else {
    Warn '没有找到可接管的物理网卡'
}

# ---------- 5. 刷缓存 + 验证 ----------
Step '刷新 DNS 缓存并验证'
& ipconfig /flushdns | Out-Null

Start-Sleep -Seconds 2
$probe = @('www.baidu.com', 'log.snssdk.com', 'www.bilibili.com')
foreach ($h in $probe) {
    try {
        $r = Resolve-DnsName -Name $h -Server 127.0.0.1 -Type A -DnsOnly -ErrorAction Stop |
             Where-Object { $_.IPAddress } | Select-Object -First 1
        if ($r) { Ok ("{0} → {1}" -f $h, $r.IPAddress) }
        else    { Warn "$h 无 A 记录" }
    } catch {
        Warn ("{0} 查询失败: {1}" -f $h, $_.Exception.Message)
    }
}

Write-Host ''
Write-Host '------------------------------------------------------------' -ForegroundColor DarkGray
Write-Host ' 部署完成' -ForegroundColor Green
Write-Host ' 面板:   http://127.0.0.1:3000   （账号 root）' -ForegroundColor Gray
Write-Host ' 数据:   C:\ProgramData\AGHMerged' -ForegroundColor Gray
Write-Host ' 日志:   C:\ProgramData\AGHMerged\logs' -ForegroundColor Gray
Write-Host ' 卸载:   powershell -ExecutionPolicy Bypass -File C:\ProgramData\AGHMerged\uninstall.ps1' -ForegroundColor Gray
Write-Host '------------------------------------------------------------' -ForegroundColor DarkGray
