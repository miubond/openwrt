# 自研 → 原厂 014：默认离线校验 + 可选实验室刷写（需 CONFIRM_LAB_FLASH=YES）。
param(
  [string]$RouterHost = '192.168.199.1',
  [string]$StockPath = "$env:USERPROFILE\Downloads\HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin",
  [string]$FactoryRecoveryPackage,
  [switch]$AuthorizeFlash
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$repo = Split-Path (Split-Path $here -Parent) -Parent
$py = Join-Path $here 'verify-firmware.py'
$report = Join-Path $env:TEMP "factory-migration-image-report-native-to-factory.json"

if (-not (Test-Path $StockPath)) {
  Write-Warning "Stock 014 not found at $StockPath — offline stock checks skipped"
} else {
  python $py $StockPath -o $report
  if ($LASTEXITCODE -ne 0) { throw 'stock 014 image verification failed' }
}

if ($FactoryRecoveryPackage -and (Test-Path -LiteralPath $FactoryRecoveryPackage)) {
  python $py $FactoryRecoveryPackage -o ($report + '.recovery.json')
  if ($LASTEXITCODE -ne 0) { throw 'factory_recovery package verification failed' }
}

if (-not $AuthorizeFlash) {
  Write-Host 'Read-only mode (no flash). Pass -AuthorizeFlash and set CONFIRM_LAB_FLASH=YES to write firmware MTD.'
  exit 0
}
if ($env:CONFIRM_LAB_FLASH -ne 'YES') {
  throw 'Refusing flash: set CONFIRM_LAB_FLASH=YES for lab device only'
}

$restore = Join-Path (Split-Path $repo -Parent) 'openwrt\.cursor\skills\mp716-ssh-restore-stock-014\scripts\restore-stock-014.ps1'
if (-not (Test-Path $restore)) {
  $restore = Join-Path $repo '..\openwrt\.cursor\skills\mp716-ssh-restore-stock-014\scripts\restore-stock-014.ps1'
}
if (-not (Test-Path $restore)) { throw "Missing restore-stock-014.ps1" }
& powershell -ExecutionPolicy Bypass -File $restore -StockPath $StockPath