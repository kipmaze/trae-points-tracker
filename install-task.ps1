[CmdletBinding()]
param(
    [switch]$RunNow
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$runScript = Join-Path $root 'run.ps1'
$taskName = 'PointsTracker'

if (-not (Test-Path -LiteralPath $runScript)) { throw "未找到 run.ps1：$runScript" }

$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Scheduled' -f $runScript

try {
    $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($existing) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }

    $action = New-ScheduledTaskAction -Execute $ps -Argument $arg -WorkingDirectory $root
    $daily = New-ScheduledTaskTrigger -Daily -At '00:05'
    $logon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERNAME"
    $logon.Delay = 'PT2M'

    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($daily, $logon) -Settings $settings -Principal $principal -Description 'Trae 积分每日记录（Points Tracker）' -Force | Out-Null
    Write-Host "已注册计划任务：$taskName（每日 00:05 + 登录后 2 分钟补跑）"
} catch {
    Write-Warning "Register-ScheduledTask 失败：$($_.Exception.Message)"
    Write-Host '尝试使用 schtasks 回退（仅每日 00:05）...'
    $tr = '"' + $ps + '" ' + $arg
    & "$env:SystemRoot\System32\schtasks.exe" /Create /TN $taskName /TR $tr /SC DAILY /ST 00:05 /F | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "schtasks 创建失败，退出码 $LASTEXITCODE" }
    Write-Host "已通过 schtasks 注册计划任务：$taskName（每日 00:05）"
}

Get-ScheduledTask -TaskName $taskName | Select-Object TaskName, State | Format-Table -AutoSize

if ($RunNow) {
    Start-ScheduledTask -TaskName $taskName
    Write-Host '已触发一次任务，稍后可用以下命令查看结果：'
    Write-Host "  Get-ScheduledTaskInfo -TaskName $taskName"
}
