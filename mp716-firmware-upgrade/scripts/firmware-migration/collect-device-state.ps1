# 只读采集实验室 MP716 状态（MTD、版本、分区哈希摘要）。不写 Flash。
param(
  [string]$RouterHost = $(if ($env:ROUTER_HOST) { $env:ROUTER_HOST } else { '192.168.199.1' }),
  [string]$Password = $(if ($env:ROUTER_SSH_PASSWORD) { $env:ROUTER_SSH_PASSWORD } elseif ($env:ROUTER_ROOT_PASSWORD) { $env:ROUTER_ROOT_PASSWORD } else { '' }),
  [string]$HostKey = $env:ROUTER_SSH_HOSTKEY,
  [string]$OutDir = $(Join-Path $env:USERPROFILE 'Downloads\mp716-migration-state')
)

$ErrorActionPreference = 'Stop'
if (-not $Password) { throw 'Set ROUTER_SSH_PASSWORD or ROUTER_ROOT_PASSWORD' }
$plink = 'C:\Program Files\PuTTY\plink.exe'
if (-not (Test-Path $plink)) { throw "Missing plink: $plink" }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$jsonPath = Join-Path $OutDir "device-state-$stamp.json"

$args = @('-ssh', "root@$RouterHost", '-pw', $Password, '-batch')
if ($HostKey) { $args += @('-hostkey', $HostKey) }
$args += @'
echo '---MTD---'; cat /proc/mtd
echo '---BOARD---'; ubus call system board 2>/dev/null || true
echo '---VERSION---'; cat /etc/openwrt_version 2>/dev/null; cat /etc/mp716-web.version 2>/dev/null
echo '---FREE---'; free; df -k /tmp
echo '---MTD3SHA---'; dd if=/dev/mtd3 bs=65536 count=1 2>/dev/null | sha256sum
'@

$raw = & $plink @args 2>&1 | Out-String
$raw | Set-Content -Path (Join-Path $OutDir "device-state-$stamp.txt") -Encoding utf8

$state = [ordered]@{
  collected_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
  router_host  = $RouterHost
  raw_excerpt  = ($raw.Substring(0, [Math]::Min(4000, $raw.Length)))
  note         = 'Read-only snapshot; full firmware hash requires dd full mtd3 offline.'
}
$state | ConvertTo-Json -Depth 4 | Set-Content -Path $jsonPath -Encoding utf8
Write-Host "Wrote $jsonPath"