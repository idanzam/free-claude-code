<#
.SYNOPSIS
  Registers (or removes) the daily read-only FCC upstream check as a per-user scheduled task.

.DESCRIPTION
  Task: \FCC\FCC Upstream Check, runs as the current user, only while that user is logged on
  (no stored password, no elevation), daily at -At (default 09:00), and catches up on the next
  logon if the time was missed. It runs deploy\windows\fcc-upstream-check.ps1 -Notify, which is
  read-only (git fetch of refs + GitHub API) and never deploys anything.

.EXAMPLE
  .\deploy\windows\register-upstream-check.ps1
  .\deploy\windows\register-upstream-check.ps1 -Unregister
#>
[CmdletBinding()]
param([string]$At = '09:00', [switch]$Unregister)
$ErrorActionPreference = 'Stop'
$TaskPath = '\FCC\'
$TaskName = 'FCC Upstream Check'

if ($Unregister) {
    Unregister-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Confirm:$false
    Write-Host "Removed $TaskPath$TaskName"
    return
}

$script = (Resolve-Path (Join-Path $PSScriptRoot 'fcc-upstream-check.ps1')).Path
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -Argument "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$script`" -Notify" `
    -WorkingDirectory (Split-Path $script -Parent)
$trigger = New-ScheduledTaskTrigger -Daily -At $At
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'Read-only daily check of upstream Free Claude Code (Alishahryar1/free-claude-code) against the local Docker deployment. Never deploys.'
Register-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -InputObject $task -Force | Out-Null
Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName | Select-Object TaskPath, TaskName, State
