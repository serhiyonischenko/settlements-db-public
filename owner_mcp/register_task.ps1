# =====================================================================
# register_task.ps1 - creates the Windows Task Scheduler job
# "settlements-owner-mcp": starts owner_mcp at logon of this user and
# restarts it if it stops. TZ v1.20, p. 6.2.
#
# Run ONCE in PowerShell (one line):
#   powershell -ExecutionPolicy Bypass -File C:\settlements-db-main\owner_mcp\register_task.ps1
# Running it again replaces the job.
# Stop:    Stop-ScheduledTask -TaskName settlements-owner-mcp
# Off:     Disable-ScheduledTask -TaskName settlements-owner-mcp
# ASCII-only on purpose.
# =====================================================================

$ErrorActionPreference = 'Stop'
$TaskName = 'settlements-owner-mcp'
$Script   = Join-Path $PSScriptRoot 'start.ps1'
$LogDir   = 'C:\settlements-backup\owner_mcp'
New-Item -ItemType Directory -Force $LogDir | Out-Null
$Console  = Join-Path $LogDir 'console.log'

$arg = ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "& ''{0}'' *>> ''{1}''"' -f $Script, $Console)
$action   = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg -WorkingDirectory $PSScriptRoot
$trigger  = New-ScheduledTaskTrigger -AtLogOn -User ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
              -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
              -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
$user     = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Settings $settings -Principal $principal -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 8
$listen = Get-NetTCPConnection -LocalPort 8765 -State Listen -ErrorAction SilentlyContinue
if ($listen) {
    Write-Host "DONE: task '$TaskName' registered and server is running on 127.0.0.1:8765" -ForegroundColor Green
} else {
    Write-Host "Task registered, but the server is not listening yet. Show the log:" -ForegroundColor Yellow
    Write-Host "  Get-Content $Console -Tail 20"
}
