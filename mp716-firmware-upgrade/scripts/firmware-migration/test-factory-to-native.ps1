# 原厂 014 → 自研最新：离线校验 factory-install / unified BIN；实机刷写需 CONFIRM_LAB_FLASH=YES。
param(
  [Parameter(Mandatory = $true)]
  [string]$NativePackage,
  [string]$RouterHost = '192.168.199.1',
  [switch]$AuthorizeFlash,
  [switch]$KeepSettings
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$verify = Join-Path $here 'verify-firmware.py'
$report = Join-Path $env:TEMP 'factory-migration-image-report-factory-to-native.json'

if (-not (Test-Path -LiteralPath $NativePackage)) { throw "Missing package: $NativePackage" }
python $verify $NativePackage -o $report
if ($LASTEXITCODE -ne 0) { throw 'native package failed migration image gate' }

if (-not $AuthorizeFlash) {
  Write-Host 'Read-only PASS. Use -AuthorizeFlash with CONFIRM_LAB_FLASH=YES for lab sysupgrade.'
  Write-Host 'Stock 014 first-install must use vendor Web streamid=4 OR staged factory-install candidate — UNVERIFIED until acceptance.'
  exit 0
}
if ($env:CONFIRM_LAB_FLASH -ne 'YES') { throw 'Set CONFIRM_LAB_FLASH=YES' }

$e2e = Join-Path (Split-Path $here -Parent) 'run-release-flash-e2e.ps1'
if (-not (Test-Path $e2e)) { throw "Missing $e2e" }
$arg = @('-PackagePath', (Resolve-Path $NativePackage).Path, '-Flash')
if (-not $KeepSettings) { $env:MP716_SYSUPGRADE_NO_KEEP = '1' }
$env:CONFIRM_RELEASE_FLASH = 'YES'
& powershell -ExecutionPolicy Bypass -File $e2e @arg