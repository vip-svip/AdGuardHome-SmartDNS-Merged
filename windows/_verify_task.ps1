<#
  验证 AGHMerged-DNS 计划任务能否真正把服务拉起来。
  步骤：杀掉两个进程 → 启动计划任务 → 每 3 秒看 53 是否回来。
#>
$ErrorActionPreference = 'Continue'
$TaskName = 'AGHMerged-DNS'

Write-Output '=== 任务定义 ==='
$t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($t) {
    $t.Actions | ForEach-Object {
        Write-Output ("Execute : " + $_.Execute)
        Write-Output ("Args    : " + $_.Arguments)
        Write-Output ("WorkDir : " + $_.WorkingDirectory)
    }
    Write-Output ("Principal: " + $t.Principal.UserId + " / RunLevel=" + $t.Principal.RunLevel)
    Write-Output ("State    : " + $t.State)
} else {
    Write-Output '任务不存在！'
    exit 1
}

Write-Output ''
Write-Output '=== 杀掉进程，模拟崩溃 ==='
Get-Process -Name AdGuardHome, dnsjson -ErrorAction SilentlyContinue | ForEach-Object {
    Write-Output ("kill " + $_.ProcessName + " PID=" + $_.Id)
    try { $_.Kill() } catch { }
}
Start-Sleep -Seconds 3
$gone = -not (Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue)
Write-Output ("53 已清空: " + $gone)

Write-Output ''
Write-Output '=== 启动计划任务 ==='
Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue

$ok = $false
for ($i = 1; $i -le 25; $i++) {
    Start-Sleep -Seconds 3
    $ep = Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue
    if ($ep) {
        $p = Get-Process -Id $ep.OwningProcess -ErrorAction SilentlyContinue
        Write-Output ("恢复成功，用时约 " + ($i * 3) + " 秒，PID=" + $ep.OwningProcess + " (" + $p.ProcessName + ")")
        $ok = $true
        break
    }
}
if (-not $ok) { Write-Output '75 秒内没恢复' }

Write-Output ''
Write-Output '=== 解析抽查 ==='
foreach ($h in 'www.baidu.com', 'log.snssdk.com', 'aiclk.com') {
    try {
        $r = Resolve-DnsName -Name $h -Server 127.0.0.1 -Type A -DnsOnly -ErrorAction Stop |
             Where-Object { $_.IPAddress } | Select-Object -First 1 -ExpandProperty IPAddress
        if ($r) { Write-Output ($h + ' -> ' + $r) } else { Write-Output ($h + ' -> 空（若是拦截域名则正常）') }
    } catch {
        Write-Output ($h + ' -> 失败: ' + $_.Exception.Message)
    }
}
