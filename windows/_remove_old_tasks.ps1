<#
  清理旧的 DohGuard 计划任务。
  这两个任务会在登录/每 3 分钟拉起 pythonw 占住 53，和新装的 AGHMerged-DNS 抢端口。
  dnsguard 目录和脚本原样保留，回滚时重新注册即可（命令见 windows\README.md）。
#>
foreach ($n in 'DohGuard', 'DohGuardWatch') {
    $t = Get-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
    if (-not $t) { Write-Output ("{0}: 不存在，跳过" -f $n); continue }

    Stop-ScheduledTask -TaskName $n -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $n -Confirm:$false -ErrorAction SilentlyContinue
    Write-Output ("{0}: 已停止并删除" -f $n)
}

Get-Process -Name pythonw -ErrorAction SilentlyContinue | ForEach-Object {
    try { $_.Kill(); Write-Output ("killed pythonw PID=" + $_.Id) } catch { }
}

Start-Sleep -Seconds 2
$ep = Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue
if ($ep) {
    $p = Get-Process -Id $ep.OwningProcess -ErrorAction SilentlyContinue
    Write-Output ("53 当前持有者: PID=" + $ep.OwningProcess + " (" + $p.ProcessName + ")")
} else {
    Write-Output '53 当前空闲'
}
