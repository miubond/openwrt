# 签名 release 包验收：验签 →（可选）刷写 → 重启后核对（刷写需 CONFIRM_RELEASE_FLASH=YES）
param(
  [string]$PackagePath,
  [string]$RouterHost = $(if ($env:ROUTER_HOST) { $env:ROUTER_HOST } else { '192.168.199.1' }),
  [switch]$Flash,
  [string]$ExpectedVersion,
  [string]$PreviousBootId
)
$ErrorActionPreference = 'Stop'
$base = "http://${RouterHost}/cgi-bin/mp716"

if ($env:POST_REBOOT_CHECK -eq '1') {
  if ($Flash -or !$ExpectedVersion -or !$PreviousBootId) {
    throw 'Post-reboot check requires -ExpectedVersion and -PreviousBootId'
  }
  $boot = (Invoke-RestMethod -Uri "$base/auth/prelogin" -TimeoutSec 15).data
  if (!$boot.bootId -or $boot.bootId -eq $PreviousBootId -or
      $boot.firmwareVersion -ne $ExpectedVersion -or
      $boot.firmwareBoot.state -ne 'SUCCESS' -or
      $boot.firmwareBoot.expectedVersion -ne $ExpectedVersion) {
    throw "Upgrade is not confirmed after reboot (version=$($boot.firmwareVersion), state=$($boot.firmwareBoot.state))"
  }
  Write-Host "BOOT_CONFIRMED version=$ExpectedVersion bootId=$($boot.bootId)"
  return
}

if (!$PackagePath -or !(Test-Path -LiteralPath $PackagePath -PathType Leaf)) {
  throw "Missing package: $PackagePath"
}
if ($Flash -and $env:CONFIRM_RELEASE_FLASH -ne 'YES') {
  throw 'Set CONFIRM_RELEASE_FLASH=YES to flash (device will reboot)'
}
$pwd = $env:ROUTER_SSH_PASSWORD
if (-not $pwd) { $pwd = $env:ROUTER_ROOT_PASSWORD }
if (-not $pwd) { throw 'Set ROUTER_SSH_PASSWORD' }

$login = Invoke-RestMethod -Uri "$base/auth/login" -Method POST `
  -Body (@{ username = 'root'; password = $pwd } | ConvertTo-Json -Compress) -ContentType 'application/json' -TimeoutSec 15
if (!$login.ok -or !$login.data.token) { throw 'Router login failed' }
$h = @{ Authorization = "Bearer $($login.data.token)" }
$engine = Invoke-RestMethod -Uri "$base/system/firmware-v2/info" -Headers $h -TimeoutSec 15
if (!$engine.ok -or $engine.data.engine -ne 'v2' -or $engine.data.model -ne 'yunxm,mp716') {
  throw 'MP716 firmware v2 is unavailable'
}
if ($Flash -and ($engine.data.upgradePolicy -ne 'production' -or
    $engine.data.flashReal -ne $true -or $engine.data.dryRunOnly -ne $false)) {
  throw 'Production flashing is not enabled on this device'
}

$bootId = ''
if ($Flash) {
  $bootId = (Invoke-RestMethod -Uri "$base/auth/prelogin" -TimeoutSec 15).data.bootId
  if (!$bootId) { throw 'Cannot read the current boot ID' }
}
$upload = Invoke-RestMethod -Uri "$base/system/firmware-v2/upload" -Method POST -Headers $h `
  -InFile (Resolve-Path -LiteralPath $PackagePath).Path -ContentType 'application/octet-stream' -TimeoutSec 120
$verified = $upload.data
if (!$upload.ok -or $verified.code -ne 0 -or $verified.signature_checked -ne $true -or
    $verified.flash_write -ne $false -or !$verified.job_id -or !$verified.firmware_version) {
  throw 'Upload did not return a verified firmware job'
}
Write-Host "VERIFIED version=$($verified.firmware_version) jobId=$($verified.job_id)"
if (!$Flash) { return }

$apply = Invoke-RestMethod -Uri "$base/system/firmware-v2/apply" -Method POST -Headers $h `
  -Body (@{ job_id = $verified.job_id; keepSettings = $true } | ConvertTo-Json -Compress) `
  -ContentType 'application/json' -TimeoutSec 60
if (!$apply.ok -or $apply.data.job_id -ne $verified.job_id -or
    $apply.data.flash_write -ne $true -or $apply.data.upgraded -ne $false) {
  throw 'Firmware submission was not confirmed'
}
Write-Host "SUBMITTED version=$($verified.firmware_version) jobId=$($verified.job_id) previousBootId=$bootId"
