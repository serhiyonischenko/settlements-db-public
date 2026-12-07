# =====================================================================
# install.ps1 - installs the read-only MCP server for the shop owner
# (owner_mcp). TZ v1.20, p. 6.2. Steps for people: docs/OWNER_MCP.md
#
# Run (PowerShell, one line; Python 3.13 must be installed first):
#   powershell -ExecutionPolicy Bypass -File C:\settlements-db-main\owner_mcp\install.ps1
#
# What it does (safe to run again):
#   1. finds Python 3.12+ (py launcher)
#   2. creates a separate environment %LOCALAPPDATA%\settlements-owner-mcp\venv
#      and installs exact versions (requirements.txt + constraints.txt)
#   3. if .env has no OWNER_MCP_JWT_KEY, adds a random one (not printed)
# Does not start anything and does not touch the database or your DBHub.
# ASCII-only on purpose.
# =====================================================================

$ErrorActionPreference = 'Stop'
$Here     = $PSScriptRoot
$RepoRoot = Split-Path -Parent $Here
$EnvFile  = Join-Path $RepoRoot '.env'
$Base     = Join-Path $env:LOCALAPPDATA 'settlements-owner-mcp'
$Venv     = Join-Path $Base 'venv'

function Fail([string]$Msg) {
    Write-Host ''
    Write-Host "ERROR: $Msg" -ForegroundColor Red
    Write-Host 'Send the text above (lines with ERROR) to the chat.'
    exit 1
}

Write-Host '--- 1/3 Python'
$py = $null
foreach ($v in @('3.13', '3.12')) {
    & py "-$v" -c "import sys; print(sys.version)" 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { $py = @('py', "-$v"); break }
}
if (-not $py) { Fail 'Python 3.13 not found. Install: winget install -e --id Python.Python.3.13' }
Write-Host ("Python: " + (& $py[0] $py[1] -c "import sys; print(sys.version.split()[0])"))

Write-Host '--- 2/3 environment and packages (a few minutes)'
New-Item -ItemType Directory -Force $Base | Out-Null
if (-not (Test-Path (Join-Path $Venv 'Scripts\python.exe'))) {
    & $py[0] $py[1] -m venv $Venv
    if ($LASTEXITCODE -ne 0) { Fail 'cannot create venv' }
}
$vpy = Join-Path $Venv 'Scripts\python.exe'
& $vpy -m pip install --disable-pip-version-check -q -r (Join-Path $Here 'requirements.txt') -c (Join-Path $Here 'constraints.txt')
if ($LASTEXITCODE -ne 0) { Fail 'pip install failed' }
& $vpy -c "import fastmcp, psycopg; print('fastmcp', fastmcp.__version__, 'psycopg', psycopg.__version__)"
if ($LASTEXITCODE -ne 0) { Fail 'packages do not import' }

Write-Host '--- 3/3 secret key for login tokens'
if (-not (Test-Path $EnvFile)) { Fail ".env not found: $EnvFile" }
$hasKey = Select-String -Path $EnvFile -Pattern '^\s*OWNER_MCP_JWT_KEY\s*=\s*\S' -Quiet
if ($hasKey) {
    Write-Host 'OWNER_MCP_JWT_KEY already set'
} else {
    $bytes = New-Object byte[] 48
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $key = [Convert]::ToBase64String($bytes)
    $text = [IO.File]::ReadAllText($EnvFile)
    if ($text -match '(?m)^\s*OWNER_MCP_JWT_KEY\s*=\s*$') {
        $text = [regex]::Replace($text, '(?m)^\s*OWNER_MCP_JWT_KEY\s*=\s*$', "OWNER_MCP_JWT_KEY=$key")
    } else {
        if (-not $text.EndsWith("`n")) { $text += "`r`n" }
        $text += "OWNER_MCP_JWT_KEY=$key`r`n"
    }
    [IO.File]::WriteAllText($EnvFile, $text, (New-Object System.Text.UTF8Encoding($false)))
    $key = $null
    Write-Host 'OWNER_MCP_JWT_KEY added to .env (not shown)'
}

Write-Host ''
Write-Host "DONE: owner_mcp installed in $Venv" -ForegroundColor Green
