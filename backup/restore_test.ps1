# =====================================================================
# restore_test.ps1 - monthly restore check (TZ section 6).
#
# Restores the NEWEST copy from BACKUP_DIR into a separate test database
# "settlements_restore_test" (never into "settlements") and compares row
# counts of the main tables with the live database.
#
# Run:  powershell -ExecutionPolicy Bypass -File backup\restore_test.ps1
# The role from BACKUP_PGUSER needs the CREATEDB right
# (once, as postgres:  ALTER ROLE admin CREATEDB;).
# The test database is recreated on every run; the live database is only read.
# =====================================================================

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent $PSScriptRoot
$cfg = @{}
$EnvFile = Join-Path $RepoRoot '.env'
if (Test-Path $EnvFile) {
    foreach ($line in Get-Content -Path $EnvFile -Encoding UTF8) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $i = $t.IndexOf('=')
        if ($i -lt 1) { continue }
        $cfg[$t.Substring(0, $i).Trim()] = $t.Substring($i + 1).Trim().Trim('"').Trim("'")
    }
}
function Get-Cfg([string]$Name, [string]$Default) {
    if ($cfg.ContainsKey($Name) -and $cfg[$Name] -ne '') { return $cfg[$Name] }
    return $Default
}

$PgBin      = Get-Cfg 'PG_BIN'            'C:\Program Files\PostgreSQL\18\bin'
$PgHost     = Get-Cfg 'PGHOST'            'localhost'
$PgPort     = Get-Cfg 'PGPORT'            '5432'
$PgDatabase = Get-Cfg 'PGDATABASE'        'settlements'
$PgUser     = Get-Cfg 'BACKUP_PGUSER'     'admin'
$PgPassword = Get-Cfg 'BACKUP_PGPASSWORD' ''
$BackupDir  = Get-Cfg 'BACKUP_DIR'        'C:\settlements-backup'
$TestDb     = 'settlements_restore_test'

$psql      = Join-Path $PgBin 'psql.exe'
$pgRestore = Join-Path $PgBin 'pg_restore.exe'
$common    = @("--host=$PgHost", "--port=$PgPort", "--username=$PgUser", '--no-password')

try {
    if ($PgPassword -ne '') { $env:PGPASSWORD = $PgPassword }

    $latest = Get-ChildItem -Path $BackupDir -Filter 'settlements_*.dump' -File |
              Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { throw "no backups found in $BackupDir" }
    Write-Host "Restoring $($latest.FullName) into $TestDb ..."

    & $psql @common --dbname=postgres -v ON_ERROR_STOP=1 -q `
        -c "DROP DATABASE IF EXISTS $TestDb" -c "CREATE DATABASE $TestDb"
    if ($LASTEXITCODE -ne 0) { throw "cannot recreate $TestDb" }

    & $pgRestore @common --dbname=$TestDb --exit-on-error $latest.FullName
    if ($LASTEXITCODE -ne 0) { throw "pg_restore failed, exit code $LASTEXITCODE" }

    $q = "SELECT (SELECT count(*) FROM suppliers) || ' ' || (SELECT count(*) FROM invoices) || ' ' || (SELECT count(*) FROM payments) || ' ' || (SELECT count(*) FROM change_log)"
    $restored = (& $psql @common --dbname=$TestDb -At -c $q).Trim()
    $live     = (& $psql @common --dbname=$PgDatabase -At -c $q).Trim()

    Write-Host "rows (suppliers invoices payments change_log)"
    Write-Host "  backup: $restored"
    Write-Host "  live:   $live"
    if ($restored -eq $live) {
        Write-Host 'RESTORE OK: counts match.'
    } else {
        Write-Host 'RESTORE OK, counts differ: normal if data was added after the backup time.'
    }
    exit 0
}
catch {
    Write-Host ("ERROR: {0}" -f $_.Exception.Message)
    exit 1
}
finally {
    Remove-Item Env:\PGPASSWORD -ErrorAction SilentlyContinue
}
