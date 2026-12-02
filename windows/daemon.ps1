#requires -RunAsAdministrator
<#
  AdGuardHome + dnsjson —— Windows 版守护进程

  由计划任务 AGHMerged-DNS 以 SYSTEM 身份在开机时拉起，之后常驻，30 秒一轮：
    - dnsjson(127.0.0.1:6055) 不在就拉起
    - smartdns(127.0.0.1:6053) 不在就拉起
    - AdGuardHome(53) 不在就拉起
    - 把活动网卡的 DNS 拉回本机：IPv4 -> 127.0.0.1，IPv6 -> ::1
      路由器 RA 下发的 IPv6 DNS（常见是 fe80::1）会让查询直接绕过 AGH，
      污染结果从这条道进来，所以 IPv6 侧也必须接管，不能只盯 IPv4。
    - 每轮向 127.0.0.1:53 发一次真实查询；连续 3 次无应答就重启 AGH
      （进程活着但不应答，只看进程名是查不出来的）
    - 每 10 分钟写一条心跳，方便确认守护本身还活着

  参数：
    -Once   只跑一轮就退出（install.ps1 首次部署时用）

  开关：
    安装目录放一个 dns-guard.off 文件，就暂停接管网卡 DNS（比如临时手动指定别的
    域名服务器）；删掉这个文件，30 秒内自动恢复接管。
#>

param([switch]$Once)

$Root   = Split-Path -Parent $MyInvocation.MyCommand.Path
$LogDir = Join-Path $Root 'logs'
$Yaml   = Join-Path $Root 'AdGuardHome.yaml'
$Log    = Join-Path $LogDir ('daemon-' + (Get-Date -Format 'yyyyMMdd') + '.log')
$GuardOff = Join-Path $Root 'dns-guard.off'

New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

function Log($msg) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    try { Add-Content -LiteralPath $Log -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Running($procName) {
    return [bool](Get-Process -Name $procName -ErrorAction SilentlyContinue)
}

# dnsjson：DoH 直连代理，AGH 的第一个上游
function Start-Dnsjson {
    if (Running 'dnsjson') { return }
    Log 'dnsjson 未运行，拉起'
    Start-Process -FilePath (Join-Path $Root 'dnsjson.exe') `
        -ArgumentList '-listen', '127.0.0.1:6055', '-bootstrap', '223.5.5.5:53' `
        -WorkingDirectory $Root -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
}

# AdGuardHome：53 端口对外，面板 3000
function Start-Agh {
    if (Running 'AdGuardHome') { return }

    # 53 被别的程序占着时不要硬起，否则会陷入不停重启
    $holder = Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue |
              Where-Object { $_.OwningProcess -ne 0 } | Select-Object -First 1
    if ($holder) {
        $pname = (Get-Process -Id $holder.OwningProcess -ErrorAction SilentlyContinue).ProcessName
        if ($pname -and $pname -ne 'AdGuardHome') {
            Log ("53 被 {0}(PID {1}) 占用，跳过本次启动" -f $pname, $holder.OwningProcess)
            return
        }
    }

    Log 'AdGuardHome 未运行，拉起'
    Start-Process -FilePath (Join-Path $Root 'AdGuardHome.exe') `
        -ArgumentList '-c', ('"' + $Yaml + '"'), '-w', ('"' + $Root + '"') `
        -WorkingDirectory $Root -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
}

# smartdns：127.0.0.1:6053 对外，转发给 6055，并自带 6080 的 Web 界面
function Start-SmartDNS {
    if (Running 'smartdns') { return }
    $dir = Join-Path $Root 'smartdns'
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'smartdns.exe'))) {
        Log 'smartdns.exe 不存在，跳过'
        return
    }
    Log 'smartdns 未运行，拉起'
    Start-Process -FilePath (Join-Path $dir 'smartdns.exe') `
        -ArgumentList '-data', $dir `
        -WorkingDirectory $dir -WindowStyle Hidden -ErrorAction SilentlyContinue | Out-Null
}

# 网卡 DNS 必须一直指向本机，否则查询绕过 AGH：污染 IP 直接进来、规则全不生效。
# DHCP 续约、切网、VPN 上下线、路由器重下发 RA 都会冲掉。
function Get-DnsGuardAdapters {
    Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq 'Up' -and
        -not $_.Virtual -and
        $_.InterfaceDescription -notmatch 'Hyper-V|WSL|VirtualBox|VMware|TAP-|Loopback|VPN|Tailscale|WireGuard'
    }
}

function Ensure-Dns {
    if (Test-Path -LiteralPath $GuardOff) { return }

    foreach ($a in Get-DnsGuardAdapters) {
        # 只接管有默认网关的网卡，避免把离线网卡也改掉
        $gw = Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
              Where-Object { $_.NextHop -ne '0.0.0.0' } | Select-Object -First 1
        if (-not $gw) { continue }

        # ---- IPv4 -> 127.0.0.1
        $v4 = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses)
        if ($v4 -notcontains '127.0.0.1') {
            try {
                Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses '127.0.0.1' -ErrorAction Stop
                Log ("IPv4 DNS 被改回: {0} (if{1})，原 {2}" -f $a.Name, $a.ifIndex, (($v4 -join ',') -replace '^$', '(自动)'))
            } catch {
                Log ("接管 IPv4 DNS 失败 {0}: {1}" -f $a.Name, $_.Exception.Message)
            }
        }

        # ---- IPv6 -> ::1（AGH 已绑 ::1；不接管的话 RA 下发的 fe80::1 会抢在前面）
        $v6 = @((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue).ServerAddresses)
        if ($v6.Count -eq 1 -and $v6[0] -eq '::1') { continue }
        try {
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses '::1' -ErrorAction Stop
            Log ("IPv6 DNS 被改回: {0} (if{1})，原 {2}" -f $a.Name, $a.ifIndex, (($v6 -join ',') -replace '^$', '(自动)'))
        } catch {
            Log ("接管 IPv6 DNS 失败 {0}: {1}" -f $a.Name, $_.Exception.Message)
        }
    }
}

# 真发一次查询问 53 有没有应答。只看进程名无法发现「进程在、解析不出」。
function Test-AghAlive {
    try {
        $q = [byte[]](0xAB,0xCD, 0x01,0x00, 0x00,0x01, 0x00,0x00, 0x00,0x00, 0x00,0x00,
                      0x06,0x67,0x69,0x74,0x68,0x75,0x62, 0x03,0x63,0x6F,0x6D, 0x00, 0x00,0x01, 0x00,0x01)
        $u = New-Object System.Net.Sockets.UdpClient
        $u.Client.ReceiveTimeout = 3000
        $u.Connect('127.0.0.1', 53)
        [void]$u.Send($q, $q.Length)
        $ep = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
        $r = $u.Receive([ref]$ep)
        $u.Dispose()
        if ($null -eq $r -or $r.Length -lt 12) { return $false }
        $rc = $r[3] -band 0x0F
        # NOERROR 或 NXDOMAIN 都说明服务在正常应答
        return (($rc -eq 0) -or ($rc -eq 3))
    } catch {
        return $false
    }
}

function Trim-Log {
    # 单文件超过 8MB 就把旧的改名轮换一次
    if (-not (Test-Path -LiteralPath $Log)) { return }
    if ((Get-Item -LiteralPath $Log).Length -lt 8MB) { return }
    try {
        Move-Item -LiteralPath $Log -Destination ($Log + '.1') -Force
    } catch { }
}

Log '=== daemon 启动 ==='

$tick = 0
$fail = 0

do {
    $tick++
    try {
        Start-Dnsjson
        Start-SmartDNS
        Start-Agh
        Ensure-Dns

        if (Running 'AdGuardHome') {
            if (Test-AghAlive) {
                if ($fail -ne 0) { Log ("53 探活恢复（此前连续失败 {0} 次）" -f $fail) }
                $fail = 0
            } else {
                $fail++
                Log ("53 探活失败，第 {0} 次" -f $fail)
                if ($fail -ge 3) {
                    Log '连续 3 次探活失败，重启 AdGuardHome'
                    Get-Process -Name AdGuardHome -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 2
                    $fail = 0
                }
            }
        }

        if ($tick % 20 -eq 0) {
            Log ("心跳: dnsjson={0} smartdns={1} agh={2} guard={3}" -f `
                (Running 'dnsjson'), (Running 'smartdns'), (Running 'AdGuardHome'), (-not (Test-Path -LiteralPath $GuardOff)))
        }

        Trim-Log
    } catch {
        Log ('本轮异常: ' + $_.Exception.Message)
    }

    if ($Once) { break }
    Start-Sleep -Seconds 30
} while ($true)

Log '=== daemon 退出 ==='
