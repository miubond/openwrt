# Windows 本地：编译 Web、同步 dist、宿主打包工具、导出 Linux 可编的 1.0.42 发布树。
param(
  [string]$Mp716Repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
  [string]$PythonExe = '',
  [switch]$SkipWebBuild,
  [switch]$SkipExport,
  [switch]$SkipHostBuild,
  [switch]$SkipPytest
)
$ErrorActionPreference = 'Stop'
$FwRoot = $Mp716Repo
$OpenwrtRoot = Split-Path $FwRoot -Parent
$WebRoot = Join-Path (Split-Path $OpenwrtRoot -Parent) 'openwrt_system'
$version = (Get-Content (Join-Path $FwRoot 'config\firmware.version') -Raw).Trim()
if ($version -ne '1.0.42') { throw "firmware.version must be 1.0.42 (got $version)" }

function Invoke-CheckedNative {
  param(
    [Parameter(Mandatory = $true)][string]$File,
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [Parameter(Mandatory = $true)][string]$Step
  )
  & $File @Arguments
  $exitCode = $LASTEXITCODE
  if ($exitCode -ne 0) { throw "$Step failed with exit code $exitCode" }
}

$Python = $null
if (-not $SkipHostBuild -or -not $SkipPytest) {
  if ($PythonExe) {
    if (-not (Test-Path -LiteralPath $PythonExe -PathType Leaf)) { throw "Python executable not found: $PythonExe" }
    $Python = (Resolve-Path -LiteralPath $PythonExe).Path
  } else {
    $Python = Get-Command python.exe -ErrorAction SilentlyContinue |
      Where-Object { $_.Source -and $_.Source -notmatch '\\Microsoft\\WindowsApps\\' } |
      Select-Object -First 1 -ExpandProperty Source
  }
  if (-not $Python) {
    throw 'No usable Python 3 was found. Install Python or pass -PythonExe; use -SkipHostBuild -SkipPytest only for source export (Linux performs release gates).'
  }
}

$Npm = Get-Command npm.cmd -ErrorAction SilentlyContinue
if (-not $SkipWebBuild -and -not $Npm) { throw 'npm.cmd was not found; install Node.js or add npm.cmd to PATH.' }

if (-not $SkipWebBuild) {
  Push-Location $WebRoot
  try { Invoke-CheckedNative -File $Npm.Source -Arguments @('run', 'build:openwrt') -Step 'Web build' }
  finally { Pop-Location }
}

$srcDist = Join-Path $WebRoot 'dist-openwrt'
$destDist = Join-Path $FwRoot 'web\dist-openwrt'
if (-not (Test-Path (Join-Path $srcDist 'index.html'))) { throw "Missing $srcDist — build:openwrt failed" }
if (Test-Path $destDist) { Remove-Item -Recurse -Force $destDist }
New-Item -ItemType Directory -Path $destDist -Force | Out-Null
Copy-Item -Path (Join-Path $srcDist '*') -Destination $destDist -Recurse -Force
$webVer = (Get-Content (Join-Path $WebRoot 'package.json') -Raw | ConvertFrom-Json).version
Write-Host "WEB_DIST $webVer -> $destDist"

Push-Location $FwRoot
try {
  if (-not $SkipHostBuild) {
    Invoke-CheckedNative -File $Python -Arguments @('scripts/build_host.py') -Step 'Host tools build'
  }
  if (-not $SkipPytest) {
    Invoke-CheckedNative -File $Python -Arguments @(
      '-m', 'pytest',
      'tests/integration/test_native_admin_stage.py',
      'tests/integration/test_sysupgrade_adapter.py::SysupgradeAdapterTests::test_production_flash_gate_allows_factory_recovery_without_switch',
      '-q', '--tb=no'
    ) -Step 'Targeted Python gate'
  }
} finally { Pop-Location }

if (-not $SkipExport) {
  & (Join-Path $PSScriptRoot 'export-working-tree-1.0.42-windows.ps1') -IncludeWebDist
}

$outDir = Join-Path $FwRoot 'build\MP716-1.0.42-incremental'
Write-Host ''
if ($SkipHostBuild -or $SkipPytest) {
  Write-Host 'WINDOWS_SOURCE_PREPARED (host checks skipped; Linux release gates still required)' -ForegroundColor Yellow
} else {
  Write-Host 'WINDOWS_PREP_AND_HOST_GATES_OK' -ForegroundColor Green
}
Write-Host "Web $webVer embedded in mp716-firmware-upgrade/web/dist-openwrt"
if (Test-Path $outDir) {
  Write-Host "Export: $outDir"
  Write-Host 'Full MP716-1.0.42.bin requires Linux: copy the .tar.gz and its .sha256, then run incremental-production-1.0.42.sh <source.tar.gz>'
}
