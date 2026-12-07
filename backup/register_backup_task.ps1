# =====================================================================
# register_backup_task.ps1 - creates the Windows Task Scheduler job
# "settlements-backup": runs backup.ps1 every day at 06:20.
#
# Run ONCE in PowerShell opened as Administrator:
#   powershell -ExecutionPolicy Bypass -File backup\register_backup_task.ps1
#
# - If the laptop was off or asleep at 06:20, the job runs as soon as possible.
# - The job wakes the laptop from sleep.
# - Runs as the current Windows user, when that user is logged on
#   (the Google Drive folder is only available in the user's session).
# Running it again replaces the job.
# =====================================================================

$ErrorActionPreference = 'Stop'

$TaskName = 'settlements-backup'
$Script   = Join-Path $PSScriptRoot 'backup.ps1'
if (-not (Test-Path $Script)) { throw "backup.ps1 not found next to this script: $Script" }

$action   = New-ScheduledTaskAction -Execute 'powershell.exe' `
              -Argument ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $Script) `
              -WorkingDirectory (Split-Path -Parent $PSScriptRoot)
$trigger  = New-ScheduledTaskTrigger -Daily -At '06:20'
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -WakeToRun `
              -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
              -ExecutionTimeLimit (New-TimeSpan -Hours 1)
$user     = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal -Force | Out-Null

Write-Host "Task '$TaskName' registered: daily at 06:20 as $user."
Write-Host "Test it now:  Start-ScheduledTask -TaskName $TaskName"
