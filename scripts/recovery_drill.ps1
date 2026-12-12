<#
 Recovery drill for ecommerce_adbms (Block 5).
 Takes a consistent full backup, simulates a destructive mistake, restores, replays the
 binary log up to just before the mistake, and validates with vw_integrity_violations.

 Prerequisites: mysql / mysqldump / mysqlbinlog on PATH, binary logging enabled (log_bin=ON),
 $env:DB_PASSWORD set. Run ONLY against a development server.

 Usage:  .\scripts\recovery_drill.ps1 -BinlogDir "C:\\ProgramData\\MySQL\\MySQL Server 8.4\\Data\\"
#>
param(
    [string]$BinlogDir = "C:\\ProgramData\\MySQL\\MySQL Server 8.4\\Data\\",
    [string]$User = "root",
    [string]$Db = "ecommerce_adbms",
    [string]$Backup = "backup_full.sql"
)
$ErrorActionPreference = "Stop"
if (-not $env:DB_PASSWORD) { throw "Set `$env:DB_PASSWORD first." }
$env:MYSQL_PWD = $env:DB_PASSWORD

function Q($sql) { mysql -u $User -N -B -e $sql $Db }

Write-Host "1) Full consistent backup (--single-transaction, routines, triggers, binlog coordinates)"
mysqldump -u $User --single-transaction --routines --triggers --events --source-data=2 --databases $Db |
    Out-File -Encoding utf8 $Backup
$coords = Select-String -Path $Backup -Pattern "CHANGE REPLICATION SOURCE TO|CHANGE MASTER TO" | Select-Object -First 1
Write-Host "   coordinates line: $($coords.Line)"
if ($coords.Line -match "SOURCE_LOG_FILE='([^']+)',\s*SOURCE_LOG_POS=(\d+)" -or
    $coords.Line -match "MASTER_LOG_FILE='([^']+)',\s*MASTER_LOG_POS=(\d+)") {
    $logFile = $Matches[1]; $logPos = $Matches[2]
} else { throw "Could not parse binlog coordinates from the dump." }

Write-Host "2) Legitimate work AFTER the backup (must survive recovery)"
Q "UPDATE inventory SET stock_qty = stock_qty + 1 WHERE warehouse_id=1 AND product_id=1"
$orders = Q "SELECT COUNT(*) FROM orders"
Start-Sleep -Seconds 2
$stopAt = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
Start-Sleep -Seconds 2

Write-Host "3) DISASTER: accidental data loss (inventory rows deleted)"
Q "SET FOREIGN_KEY_CHECKS=0; DELETE FROM inventory;"
Write-Host "   inventory rows now: $(Q 'SELECT COUNT(*) FROM inventory')"

Write-Host "4) Restore the full backup"
Get-Content $Backup -Raw | mysql -u $User

Write-Host "5) Point-in-time replay of the binary log: $logFile from pos $logPos until $stopAt"
mysqlbinlog --start-position=$logPos --stop-datetime="$stopAt" --database=$Db (Join-Path $BinlogDir $logFile) |
    mysql -u $User

Write-Host "6) Validate"
Write-Host "   inventory rows : $(Q 'SELECT COUNT(*) FROM inventory')"
Write-Host "   orders         : $(Q 'SELECT COUNT(*) FROM orders') (was $orders)"
Write-Host "   violations     : $(Q 'SELECT COUNT(*) FROM vw_integrity_violations')  (expect 0)"
