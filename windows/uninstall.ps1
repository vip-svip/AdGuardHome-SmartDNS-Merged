#requires -RunAsAdministrator
<#
  AdGuardHome + dnsjson —— Windows 版卸载

  做的事：
    1. 停掉计划任务并删除
    2. 杀掉 dnsjson / AdGuardHome 进程
    3. 按 dns-backup.json 把网卡 DNS 还原（原来自动获取的恢复自动获取）
    4. 刷 DNS 缓存
    5. 目录默认保留（加 -Purge 才删）
#>

param([switch]$Purge)

$ErrorActionPreference = 'Continue'

$Root     = 'C:\ProgramData\AGHMerged'
$TaskName = 'AGHMerged-DNS'

function Step($m) { Write-Host "[*] $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "[+] $m" -ForegroundColor Green }
function Warn($m) { Write-Host "[!] $m" -ForegroundColor Yellow }

Step '停止计划任务'
Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Ok '计划任务已删除'

Step '结束进程'
foreach ($n in 'AdGuardHome', 'dnsjson') {
    Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.Kill(); Ok "$n (PID $($_.Id)) 已结束" } catch { Warn "$n 结束失败: $($_.Exception.Message)" }
    }
}

Step '还原网卡 DNS'
$backupFile = Join-Path $Root 'dns-backup.json'
if (Test-Path -LiteralPath $backupFile) {
    $backup = Get-Content -LiteralPath $backupFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($b in $backup) {
        $a = Get-NetAdapter -InterfaceIndex $b.ifIndex -ErrorAction SilentlyContinue
        if (-not $a) { continue }

        try {
            if ($b.dhcp -eq 'Enabled') {
                Set-DnsClientServerAddress -InterfaceIndex $b.ifIndex -ResetServerAddresses -ErrorAction Stop
                Ok ("{0} 已恢复为自动获取" -f $a.Name)
            } elseif ($b.servers -and $b.servers.Count -gt 0) {
                Set-DnsClientServerAddress -InterfaceIndex $b.ifIndex -ServerAddresses $b.servers -ErrorAction Stop
                Ok ("{0} 已恢复为 {1}" -f $a.Name, ($b.servers -join ','))
            } else {
                Set-DnsClientServerAddress -InterfaceIndex $b.ifIndex -ResetServerAddresses -ErrorAction Stop
                Ok ("{0} 已恢复为自动获取" -f $a.Name)
            }
        } catch {
            Warn ("{0} 还原失败: {1}" -f $a.Name, $_.Exception.Message)
        }
    }
} else {
    Warn "没有 $backupFile，跳过还原（手动把网卡 DNS 改回自动即可）"
}

Step '刷新 DNS 缓存'
& ipconfig /flushdns | Out-Null
Ok '完成'

if ($Purge) {
    Step "删除 $Root"
    Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue
    Ok '目录已删除'
} else {
    Write-Host "  数据目录保留在 $Root（加 -Purge 可一并删除）" -ForegroundColor Gray
}
