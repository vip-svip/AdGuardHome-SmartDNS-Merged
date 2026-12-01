#requires -RunAsAdministrator
<#
  AdGuardHome + dnsjson —— Windows 版守护进程

  由计划任务 AGHMerged-DNS 以 SYSTEM 身份在开机时拉起，之后常驻：
    - dnsjson(127.0.0.1:6055) 不在就拉起
    - AdGuardHome(127.0.0.1:53) 不在就拉起
    - 每轮检查活动网卡的 IPv4 DNS 是否还是 127.0.0.1，被 DHCP 改回去就改回来

  参数：
    -Once   只跑一轮就退出（install.ps1 首次部署时用）
#>

param([switch]$Once)

$Root   = Split-Path -Parent $MyInvocation.MyCommand.Path
$LogDir = Join-Path $Root 'logs'
$Yaml   = Join-Path $Root 'AdGuardHome.yaml'
$Log    = Join-Path $LogDir ('daemon-' + (Get-Date -Format 'yyyyMMdd') + '.log')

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

# 网卡 DNS 必须一直指向 127.0.0.1；DHCP 续约、切网、VPN 上下线都会冲掉
function Ensure-Dns {
    $adapters = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq 'Up' -and
        -not $_.Virtual -and
        $_.InterfaceDescription -notmatch 'Hyper-V|WSL|VirtualBox|VMware|TAP-|Loopback|VPN|Tailscale|WireGuard'
    }

    foreach ($a in $adapters) {
        $cur = (Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses
        if ($cur -contains '127.0.0.1') { continue }

        # 只接管「有默认网关」的网卡，避免把离线网卡也改掉
        $gw = (Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
               Where-Object { $_.NextHop -ne '0.0.0.0' } | Select-Object -First 1)
        if (-not $gw) { continue }

        try {
            Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses '127.0.0.1' -ErrorAction Stop
            Log ("DNS 被改回，已重新接管: {0} (if{1})，原 {2}" -f $a.Name, $a.ifIndex, (($cur -join ',') -replace '^$', '(自动)'))
        } catch {
            Log ("接管 DNS 失败 {0}: {1}" -f $a.Name, $_.Exception.Message)
        }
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

do {
    try {
        Start-Dnsjson
        Start-SmartDNS
        Start-Agh
        Ensure-Dns
        Trim-Log
    } catch {
        Log ('本轮异常: ' + $_.Exception.Message)
    }

    if ($Once) { break }
    Start-Sleep -Seconds 30
} while ($true)

Log '=== daemon 退出 ==='
