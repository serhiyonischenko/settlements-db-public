# =====================================================================
# start.ps1 - runs owner_mcp (read-only MCP server for the shop owner).
# Normally started by the task "settlements-owner-mcp" (register_task.ps1).
# Manual run, to see errors in the window:
#   powershell -ExecutionPolicy Bypass -File C:\settlements-db-main\owner_mcp\start.ps1
# Listens only on 127.0.0.1:8765; outside only through Tailscale Funnel.
# Logs: C:\settlements-backup\owner_mcp\ (server.log, audit.log, console.log)
# ASCII-only on purpose.
# =====================================================================

$ErrorActionPreference = 'Stop'
$vpy = Join-Path $env:LOCALAPPDATA 'settlements-owner-mcp\venv\Scripts\python.exe'
if (-not (Test-Path $vpy)) { Write-Host 'ERROR: run install.ps1 first' -ForegroundColor Red; exit 1 }
$env:PYTHONIOENCODING = 'utf-8'
$env:PYTHONUTF8 = '1'
$server = Join-Path $PSScriptRoot 'server.py'
# Python writes its log to stderr. Windows PowerShell 5.1 turns stderr lines
# of a native program into errors when output is redirected (the task writes
# to console.log), and with 'Stop' that kills the script right after start.
# So errors do not stop us here, and stderr lines are turned back into
# plain text before they reach the log.
$ErrorActionPreference = 'Continue'
& $vpy $server 2>&1 | ForEach-Object { "$_" }
exit $LASTEXITCODE
