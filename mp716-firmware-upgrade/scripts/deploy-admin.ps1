# 生产管理面部署：Vue dist-openwrt + 正式升级 ucode 栈（不含实验室开关）
param(
  [string]$RouterHost = '10.251.0.140',
  [string]$RamWeb = '',
  [string]$WebDist = '',
  [string]$ReleasePubPath = '',
  [switch]$SkipWeb,
  [switch]$KeepLaboratoryPolicy,
  # 默认开启生产刷写门；仅在需要“仅验签”时传 -ClosedFlash
  [switch]$ClosedFlash
)
$ErrorActionPreference = 'Stop'
if ($env:ROUTER_HOST) { $RouterHost = $env:ROUTER_HOST }
if (-not $RamWeb) { $RamWeb = (Resolve-Path (Join-Path $PSScriptRoot '..\integration\ram-web')).Path }
if (-not $WebDist) {
  $srcRoot = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
  $WebDist = Join-Path $srcRoot 'openwrt_system\dist-openwrt'
}
if (-not $SkipWeb) {
  $WebDist = (Resolve-Path $WebDist).Path
  if (-not (Test-Path (Join-Path $WebDist 'index.html'))) {
    throw "Missing $WebDist — run: cd openwrt_system; npm run build:openwrt"
  }
}

$PushRaw = Join-Path $PSScriptRoot 'ssh-push-raw.py'
function Push-RawFile {
  param([string]$LocalPath, [string]$RemotePath, [string]$Mode = '644', [switch]$Text, [int]$ExpectSize = 0)
  $pyArgs = @($PushRaw, $RouterHost, $LocalPath, $RemotePath, '--mode', $Mode)
  if ($Text) { $pyArgs += '--text' }
  if ($ExpectSize) { $pyArgs += @('--expect-size', $ExpectSize) }
  & python @pyArgs
  if ($LASTEXITCODE -ne 0) { throw "ssh push failed: $RemotePath" }
}

$files = @(
  'httpd.uc', 'build-meta.uc', 'capabilities.uc', 'dispatch.uc', 'native-routes.json',
  'admin-tick.uc', 'admin-state.uc', 'firmware-job.uc', 'firmware-apply.uc', 'firmware-verify-task.uc',
  'firmware-boot-confirm.uc', 'factory-recovery.uc', 'recovery-supervisor.uc', 'system-admin.uc',
  'upgrade-policy.uc', 'physical-ports.uc', 'mp716-open-production-gate.sh',
  'mp716-migration-production-flash.sh', 'mp716-port-map-defaults.sh', 'mp716-upgrade-keep-sync.sh'
)
foreach ($f in $files) {
  $p = Join-Path $RamWeb $f
  if ($f -eq 'mp716-migration-production-flash.sh') {
    $p = Join-Path (Join-Path $RamWeb '..') 'migration\mp716-migration-production-flash.sh'
  }
  if (-not (Test-Path $p)) { throw "Missing $p" }
}
foreach ($f in $files) {
  $local = Join-Path $RamWeb $f
  if ($f -eq 'mp716-migration-production-flash.sh') {
    $local = Join-Path (Join-Path $RamWeb '..') 'migration\mp716-migration-production-flash.sh'
  }
  if (-not (Test-Path $local)) { throw "Missing $local" }
  $mode = if ($f -match '\.sh$') { '755' } else { '644' }
  Push-RawFile -LocalPath $local -RemotePath "/usr/share/mp716/$f" -Mode $mode -Text
}
foreach ($f in @('port-links.sh')) {
  $local = Join-Path $RamWeb $f
  if (Test-Path $local) {
    Push-RawFile -LocalPath $local -RemotePath "/usr/share/mp716/$f" -Mode '755' -Text
  }
}
$cgiLocal = Join-Path $RamWeb 'cgi-mp716'
if (Test-Path $cgiLocal) {
  Push-RawFile -LocalPath (Resolve-Path $cgiLocal).Path -RemotePath '/www/cgi-bin/mp716' -Mode '755' -Text
}

$sysupLocal = Join-Path $RamWeb '..\openwrt-package\files\usr\sbin\mp716-sysupgrade'
if (Test-Path $sysupLocal) {
  Push-RawFile -LocalPath (Resolve-Path $sysupLocal).Path -RemotePath '/usr/sbin/mp716-sysupgrade' -Mode '755' -Text
}
$stockVerifyLocal = Join-Path $RamWeb '..\openwrt-package\files\usr\sbin\mp716-stock-014-verify'
if (Test-Path $stockVerifyLocal) {
  Push-RawFile -LocalPath (Resolve-Path $stockVerifyLocal).Path -RemotePath '/usr/sbin/mp716-stock-014-verify' -Mode '755' -Text
}

$policyRemote = if ($KeepLaboratoryPolicy) {
  @'
mkdir -p /etc/mp716-upgrade /etc/mp716
[ -f /etc/mp716-upgrade/upgrade-policy ] || echo laboratory > /etc/mp716-upgrade/upgrade-policy
touch /etc/mp716/allow-flash-upgrade
chmod 600 /etc/mp716/allow-flash-upgrade
touch /etc/mp716/allow-factory-recovery
chmod 644 /etc/mp716/allow-factory-recovery
grep -qxF /etc/mp716/allow-factory-recovery /lib/upgrade/keep.d/mp716-admin 2>/dev/null || \
  echo /etc/mp716/allow-factory-recovery >> /lib/upgrade/keep.d/mp716-admin
'@
} elseif ($ClosedFlash) {
  @'
mkdir -p /etc/mp716-upgrade
echo production > /etc/mp716-upgrade/upgrade-policy
[ -f /etc/mp716-upgrade/flash-gate ] || echo closed > /etc/mp716-upgrade/flash-gate
[ -f /etc/mp716-upgrade/platform ] || echo unconfirmed > /etc/mp716-upgrade/platform
chmod 644 /etc/mp716-upgrade/upgrade-policy /etc/mp716-upgrade/flash-gate /etc/mp716-upgrade/platform
rm -f /etc/mp716/allow-flash-upgrade
for p in /etc/mp716-upgrade/flash-gate /etc/mp716-upgrade/platform /etc/mp716-upgrade/upgrade-policy; do
  grep -qxF "$p" /lib/upgrade/keep.d/mp716-admin 2>/dev/null || echo "$p" >> /lib/upgrade/keep.d/mp716-admin
done
'@
} else {
  @'
mkdir -p /etc/mp716-upgrade
echo production > /etc/mp716-upgrade/upgrade-policy
printf '%s\n' operator-waived > /etc/mp716-upgrade/recovery-policy
printf '%s\n' operator-approved > /etc/mp716-upgrade/flash-gate
printf '%s\n' confirmed > /etc/mp716-upgrade/platform
if [ -f /etc/mp716-upgrade/upgrade.pub ] && [ "$(wc -c < /etc/mp716-upgrade/upgrade.pub)" -eq 32 ]; then
  sha256sum /etc/mp716-upgrade/upgrade.pub | awk '{print $1}' > /etc/mp716-upgrade/production-release.sha256
fi
chmod 644 /etc/mp716-upgrade/upgrade-policy /etc/mp716-upgrade/flash-gate /etc/mp716-upgrade/platform \
  /etc/mp716-upgrade/recovery-policy /etc/mp716-upgrade/production-release.sha256 2>/dev/null || true
rm -f /etc/mp716/allow-flash-upgrade
mkdir -p /etc/mp716
touch /etc/mp716/allow-factory-recovery
chmod 644 /etc/mp716/allow-factory-recovery
for p in /etc/mp716-upgrade/flash-gate /etc/mp716-upgrade/platform /etc/mp716-upgrade/upgrade-policy \
  /etc/mp716-upgrade/recovery-policy /etc/mp716-upgrade/production-release.sha256 \
  /etc/mp716/allow-factory-recovery; do
  grep -qxF "$p" /lib/upgrade/keep.d/mp716-admin 2>/dev/null || echo "$p" >> /lib/upgrade/keep.d/mp716-admin
done
'@
}
ssh "root@$RouterHost" $policyRemote

$portTpl = Join-Path $RamWeb 'port-map-chassis-default.json'
$portDefaultsSh = Join-Path $RamWeb 'mp716-port-map-defaults.sh'
if (Test-Path $portTpl) {
  Push-RawFile -LocalPath (Resolve-Path $portTpl).Path -RemotePath '/usr/share/mp716/port-map-chassis-default.json' -Mode '644' -Text
}
if (Test-Path $portDefaultsSh) {
  Push-RawFile -LocalPath (Resolve-Path $portDefaultsSh).Path -RemotePath '/usr/share/mp716/mp716-port-map-defaults.sh' -Mode '755' -Text
}
$portMapsDir = Join-Path $RamWeb 'port-maps'
if (Test-Path $portMapsDir) {
  ssh "root@$RouterHost" 'mkdir -p /usr/share/mp716/port-maps'
  Get-ChildItem -Path $portMapsDir -Filter '*.json' | ForEach-Object {
    Push-RawFile -LocalPath $_.FullName -RemotePath "/usr/share/mp716/port-maps/$($_.Name)" -Mode '644' -Text
  }
}
ssh "root@$RouterHost" '/bin/sh /usr/share/mp716/mp716-port-map-defaults.sh 2>/dev/null || true'
$lanMacRaw = (ssh -o ConnectTimeout=12 "root@$RouterHost" "jsonfilter -e '@.network.lan.macaddr' /etc/board.json 2>/dev/null" 2>$null)
$lanMac = if ($lanMacRaw) { $lanMacRaw.Trim().ToLower() } else { '' }
if ($lanMac -match '^([0-9a-f]{2}:){5}[0-9a-f]{2}$') {
  $p0Label = (ssh -o ConnectTimeout=12 "root@$RouterHost" "jsonfilter -i /etc/mp716-admin/port-map.json -e '@.mappings[0].label' 2>/dev/null" 2>$null)
  if (($p0Label | ForEach-Object { $_.Trim() }) -ne 'LAN4') {
    Write-Warning "port-map P0 label is not LAN4 on $RouterHost (got: $p0Label); check /etc/mp716-admin/port-map.json"
  }
} elseif (-not $lanMac) {
  Write-Warning "Could not read LAN MAC from $RouterHost for port-map check"
}

if ($ReleasePubPath -and (Test-Path $ReleasePubPath)) {
  Push-RawFile -LocalPath (Resolve-Path $ReleasePubPath).Path -RemotePath '/etc/mp716-upgrade/upgrade.pub' -ExpectSize 32
}

if (-not $SkipWeb) {
  $stage = Join-Path $env:TEMP 'mp716-www-deploy'
  if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
  New-Item -ItemType Directory -Path $stage | Out-Null
  Copy-Item -Recurse "$WebDist\*" $stage
  $webPkg = Join-Path (Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent) 'openwrt_system\package.json'
  $webVer = if (Test-Path $webPkg) { (Get-Content $webPkg -Raw | ConvertFrom-Json).version } else { '' }
  if ($webVer) {
    Set-Content -Path (Join-Path $stage 'WEB_VERSION.txt') -Value $webVer -Encoding ascii -NoNewline
  }
  $tar = Join-Path $env:TEMP 'mp716-www-deploy.tgz'
  if (Test-Path $tar) { Remove-Item -Force $tar }
  & tar -czf $tar -C $stage .
  Push-RawFile -LocalPath $tar -RemotePath '/tmp/mp716-www.tgz' -Mode '600'
  ssh "root@$RouterHost" @'
set -e
rm -rf /tmp/www
mkdir -p /tmp/www
tar xzf /tmp/mp716-www.tgz -C /tmp/www
if [ -d /tmp/www/assets ]; then
  rm -rf /www/mp716/assets.staging
  mkdir -p /www/mp716/assets.staging
  cp -a /tmp/www/assets/. /www/mp716/assets.staging/
  rm -rf /www/mp716/assets
  mv /www/mp716/assets.staging /www/mp716/assets
fi
cp -a /tmp/www/. /www/mp716/
cp -f /tmp/www/index.html /www/index.html
cp -f /tmp/www/index.html /www/mp716/index.html
[ -f /tmp/www/WEB_VERSION.txt ] && cp -f /tmp/www/WEB_VERSION.txt /etc/mp716-web.version
rm -rf /tmp/mp716-api-cache /tmp/www /tmp/mp716-www.tgz
sh /usr/share/mp716/mp716-ucode-compile.sh 2>/dev/null || true
'@
}

$cloudFiles = @(
  'cloud-report-lib.uc', 'cloud-report.uc', 'cloud-wan.uc', 'cloud-wg-decrypt.sh', 'mp716-cloud-bootstrap.sh'
)
foreach ($f in $cloudFiles) {
  $p = Join-Path $RamWeb $f
  if (Test-Path $p) {
    $mode = if ($f -match '\.sh$') { '755' } else { '644' }
    Push-RawFile -LocalPath $p -RemotePath "/usr/share/mp716/$f" -Mode $mode -Text
  }
}
$cloudSecret = $env:ROUTER_REPORT_SECRET
if (-not $cloudSecret) { $cloudSecret = $env:MP716_CLOUD_SECRET }
if ($cloudSecret) {
  $secretStage = Join-Path $env:TEMP 'router-report.secret'
  Set-Content -Path $secretStage -Value $cloudSecret.Trim() -Encoding ascii -NoNewline
  Push-RawFile -LocalPath $secretStage -RemotePath '/etc/mp716-upgrade/router-report.secret' -Mode '600' -Text
  Remove-Item -Force $secretStage -ErrorAction SilentlyContinue
  ssh "root@$RouterHost" @'
mkdir -p /etc/mp716-upgrade
grep -qxF /etc/mp716-upgrade/router-report.secret /lib/upgrade/keep.d/mp716-admin 2>/dev/null || \
  echo /etc/mp716-upgrade/router-report.secret >> /lib/upgrade/keep.d/mp716-admin
'@
}
Push-RawFile -LocalPath (Join-Path $RamWeb 'mp716-cloud-report.init') -RemotePath '/etc/init.d/mp716-cloud-report' -Mode '755' -Text
ssh "root@$RouterHost" 'sh /usr/share/mp716/mp716-cloud-bootstrap.sh && /etc/init.d/mp716-cloud-report restart && /etc/init.d/mp716-cloud-report running'
if ($LASTEXITCODE -ne 0) { throw "Cloud Agent failed to start on $RouterHost" }

ssh "root@$RouterHost" 'sh /usr/share/mp716/mp716-ucode-compile.sh 2>/dev/null || true; rm -rf /tmp/mp716-api-cache; echo DEPLOY_ADMIN_OK'
$flashNote = if ($KeepLaboratoryPolicy) { 'laboratory+allow-flash' } elseif ($ClosedFlash) { 'production closed-flash' } else { 'production flash-open' }
Write-Host "Deployed admin + upgrade stack to $RouterHost ($flashNote)"
