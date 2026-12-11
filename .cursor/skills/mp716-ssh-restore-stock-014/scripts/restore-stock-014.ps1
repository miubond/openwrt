# SSH 写 firmware 分区恢复原厂 014。需要 $env:ROUTER_SSH_PASSWORD 与用户确认（非 -WhatIf 时）。
param(
  [string]$RouterHost = $(if ($env:ROUTER_HOST) { $env:ROUTER_HOST } else { '192.168.199.1' }),
  [Parameter(Mandatory = $true)]
  [string]$StockPath,
  [string]$Password = $(if ($env:ROUTER_SSH_PASSWORD) { $env:ROUTER_SSH_PASSWORD } elseif ($env:ROUTER_ROOT_PASSWORD) { $env:ROUTER_ROOT_PASSWORD } else { '' }),
  [string]$HostKey = $env:ROUTER_SSH_HOSTKEY,
  [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
$ExpectedSha = '28b9a075a5e298159a0a49b5372659d264a8cf686c8171ef2d7dff8320e02733'
$plink = 'C:\Program Files\PuTTY\plink.exe'
$pscp = 'C:\Program Files\PuTTY\pscp.exe'
$audit = Join-Path $PSScriptRoot '..\..\..\..\mp716-firmware-upgrade\packer\audit_vendor_image.py'
if (-not (Test-Path -LiteralPath $audit)) {
  throw "Missing audit script: $audit"
}

if (-not $Password) { throw 'Set ROUTER_SSH_PASSWORD or ROUTER_ROOT_PASSWORD' }
if (-not (Test-Path $plink)) { throw "Missing plink: $plink" }
if (-not (Test-Path $StockPath)) { throw "Missing stock image: $StockPath" }

$localSha = (Get-FileHash -Algorithm SHA256 -LiteralPath $StockPath).Hash.ToLower()
if ($localSha -ne $ExpectedSha) { throw "Stock SHA mismatch: $localSha" }

python $audit $StockPath | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'audit_vendor_image.py failed' }

$plinkArgs = @('-ssh', "root@$RouterHost", '-pw', $Password, '-batch')
$pscpArgs = @('-pw', $Password)
if ($HostKey) {
  $plinkArgs += @('-hostkey', $HostKey)
  $pscpArgs += @('-hostkey', $HostKey)
}

if (-not (Test-Connection -ComputerName $RouterHost -Count 1 -Quiet)) {
  throw "Router not reachable: $RouterHost"
}

$backup = Join-Path $env:USERPROFILE "Downloads\MP716-firmware-backup-before-014-$(Get-Date -Format 'yyyyMMdd-HHmmss').bin"
Write-Host "Backup -> $backup"
& $plink @plinkArgs 'dd if=/dev/mtd3 of=/tmp/mtd3-backup-pre014.bin bs=65536 2>/dev/null; ls -l /tmp/mtd3-backup-pre014.bin'
& $pscp @pscpArgs "root@${RouterHost}:/tmp/mtd3-backup-pre014.bin" $backup
Write-Host "Backup size=$((Get-Item -LiteralPath $backup).Length)"

if ($WhatIf) {
  Write-Host 'WhatIf: skip upload and mtd write'
  exit 0
}

& $pscp @pscpArgs $StockPath "root@${RouterHost}:/tmp/stock014.bin"
$remoteSha = (& $plink @plinkArgs 'sha256sum /tmp/stock014.bin').Split()[0]
if ($remoteSha -ne $ExpectedSha) { throw "Remote SHA mismatch: $remoteSha" }

Write-Host 'Writing firmware and rebooting...'
& $plink @plinkArgs 'sync; mtd -r write /tmp/stock014.bin firmware'
Write-Host 'Done (connection may have dropped). Verify HTTP stock UI and document result.'