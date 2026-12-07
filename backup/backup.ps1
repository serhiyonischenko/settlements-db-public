# =====================================================================
# backup.ps1 - daily backup of the "settlements" database (TZ section 6).
#
# What it does:
#   1. pg_dump (custom format, -Fc) into BACKUP_DIR, file settlements_YYYY-MM-DD_HHmm.dump
#   2. checks that the file is readable (pg_restore --list)
#   3. copies it to BACKUP_GDRIVE_DIR (Google Drive folder), if set
#   4. deletes copies older than BACKUP_KEEP_DAYS (default 30) in both folders,
#      but keeps the first copy of every month forever
#   5. writes a line to BACKUP_DIR\backup.log
#
# Password: NOT stored here. Taken from BACKUP_PGPASSWORD in the .env file
# (repository root, never committed) or, if empty, from
# %APPDATA%\postgresql\pgpass.conf.
#
# Run by hand:      powershell -ExecutionPolicy Bypass -File backup\backup.ps1
# Daily at 06:20:   backup\register_backup_task.ps1 (run once)
#
# The file is ASCII-only on purpose: Windows PowerShell 5.1 misreads
# non-ASCII characters in scripts saved without BOM.
# =====================================================================

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$EnvFile  = Join-Path $RepoRoot '.env'

function Read-DotEnv([string]$Path) {
    $result = @{}
    if (-not (Test-Path $Path)) { return $result }
    foreach ($line in Get-Content -Path $Path -Encoding UTF8) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $i = $t.IndexOf('=')
        if ($i -lt 1) { continue }
        $k = $t.Substring(0, $i).Trim()
        $v = $t.Substring($i + 1).Trim()
        if ($v.Length -ge 2 -and (($v.StartsWith('"') -and $v.EndsWith('"')) -or ($v.StartsWith("'") -and $v.EndsWith("'")))) {
            $v = $v.Substring(1, $v.Length - 2)
        }
        $result[$k] = $v
    }
    return $result
}

$cfg = Read-DotEnv $EnvFile
function Get-Cfg([string]$Name, [string]$Default) {
    if ($cfg.ContainsKey($Name) -and $cfg[$Name] -ne '') { return $cfg[$Name] }
    return $Default
}

$PgBin      = Get-Cfg 'PG_BIN'           'C:\Program Files\PostgreSQL\18\bin'
$PgHost     = Get-Cfg 'PGHOST'           'localhost'
$PgPort     = Get-Cfg 'PGPORT'           '5432'
$PgDatabase = Get-Cfg 'PGDATABASE'       'settlements'
$PgUser     = Get-Cfg 'BACKUP_PGUSER'    'admin'
$PgPassword = Get-Cfg 'BACKUP_PGPASSWORD' ''
$BackupDir  = Get-Cfg 'BACKUP_DIR'       'C:\settlements-backup'
$GDriveDir  = Get-Cfg 'BACKUP_GDRIVE_DIR' ''
$KeepDays   = [int](Get-Cfg 'BACKUP_KEEP_DAYS' '30')

$PgDump    = Join-Path $PgBin 'pg_dump.exe'
$PgRestore = Join-Path $PgBin 'pg_restore.exe'

if (-not (Test-Path $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir | Out-Null }
$LogFile = Join-Path $BackupDir 'backup.log'

function Write-Log([string]$Message) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    Write-Host $line
}

# Delete *.dump older than $Days, except the earliest copy of each month.
function Remove-OldBackups([string]$Dir, [int]$Days) {
    $files = Get-ChildItem -Path $Dir -Filter 'settlements_*.dump' -File | Sort-Object Name
    $monthly = @{}
    foreach ($f in $files) {
        if ($f.Name -match '^settlements_(\d{4}-\d{2})-\d{2}_\d{4}\.dump$') {
            $m = $Matches[1]
            if (-not $monthly.ContainsKey($m)) { $monthly[$m] = $f.Name }
        }
    }
    $limit = (Get-Date).AddDays(-$Days)
    foreach ($f in $files) {
        if ($monthly.Values -contains $f.Name) { continue }
        if ($f.LastWriteTime -lt $limit) {
            Remove-Item -Path $f.FullName -Force
            Write-Log ("removed old copy {0}" -f $f.FullName)
        }
    }
}

try {
    if (-not (Test-Path $PgDump)) { throw "pg_dump not found: $PgDump (set PG_BIN in .env)" }

    $stamp  = Get-Date -Format 'yyyy-MM-dd_HHmm'
    $target = Join-Path $BackupDir ("settlements_{0}.dump" -f $stamp)

    # Password only for the child processes of this script; never printed.
    if ($PgPassword -ne '') { $env:PGPASSWORD = $PgPassword }

    & $PgDump --host=$PgHost --port=$PgPort --username=$PgUser --no-password `
              --format=custom --file=$target $PgDatabase
    if ($LASTEXITCODE -ne 0) { throw "pg_dump failed, exit code $LASTEXITCODE" }

    $size = (Get-Item $target).Length
    if ($size -le 0) { throw "backup file is empty: $target" }

    & $PgRestore --list $target | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "pg_restore --list cannot read $target" }

    Write-Log ("OK {0} ({1:N0} KB)" -f $target, ($size / 1KB))

    if ($GDriveDir -ne '') {
        if (Test-Path $GDriveDir) {
            Copy-Item -Path $target -Destination $GDriveDir -Force
            Write-Log ("copied to {0}" -f $GDriveDir)
            Remove-OldBackups $GDriveDir $KeepDays
        } else {
            Write-Log ("WARNING: Google Drive folder not found: {0}" -f $GDriveDir)
        }
    }

    Remove-OldBackups $BackupDir $KeepDays
    exit 0
}
catch {
    Write-Log ("ERROR: {0}" -f $_.Exception.Message)
    exit 1
}
finally {
    Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
}
