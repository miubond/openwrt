# 实验室验收：升级相关修复（需 PC 已 configure-lab-pc-ethernet.ps1，路由 192.168.199.1 在线）
param(
  [string]$RouterHost = '192.168.199.1',
  [string]$Password = $(if ($env:ROUTER_SSH_PASSWORD) { $env:ROUTER_SSH_PASSWORD } else { 'admin' }),
  [string]$HostKey = $(if ($env:ROUTER_SSH_HOSTKEY) { $env:ROUTER_SSH_HOSTKEY } else { 'SHA256:hGfcqhCqTNJUxGhMvZpMYf47XvLRGgbQTohf/dJPjrE' }),
  [string]$ExpectedWeb = '0.2.27',
  [string]$ExpectedFw = '1.0.41'
)
$ErrorActionPreference = 'Stop'
$plink = 'C:\Program Files\PuTTY\plink.exe'
$fail = 0
function Ok($msg) { Write-Host "[OK] $msg" -ForegroundColor Green }
function Bad($msg) { Write-Host "[FAIL] $msg" -ForegroundColor Red; $script:fail++ }

$ip = Get-NetIPAddress -InterfaceAlias '以太网' -AddressFamily IPv4 -ErrorAction SilentlyContinue |
  Where-Object { $_.IPAddress -eq '192.168.199.100' } | Select-Object -First 1
if (-not $ip) { Bad 'PC 以太网未配置 192.168.199.100，先以管理员运行 scripts/lab/configure-lab-pc-ethernet.ps1' }

try {
  $pre = Invoke-RestMethod -Uri "http://${RouterHost}/cgi-bin/mp716/auth/prelogin" -TimeoutSec 15
  if ($pre.ok) { Ok 'HTTP prelogin' } else { Bad 'prelogin not ok' }
} catch { Bad "HTTP prelogin: $_" }

$code = curl.exe -sf -o NUL -w '%{http_code}' --connect-timeout 12 "http://${RouterHost}/index.html"
if ($code -eq '200') { Ok 'index.html 200' } else { Bad "index.html HTTP $code" }

if (-not (Test-Path $plink)) { Bad "missing plink" } else {
  $remote = @'
echo WEB=$(cat /etc/mp716-web.version)
echo FW=$(head -1 /etc/mp716-build.version)
echo P0=$(jsonfilter -i /etc/mp716-admin/port-map.json -e '@.mappings[0].label')
echo P3=$(jsonfilter -i /etc/mp716-admin/port-map.json -e '@.mappings[3].label')
echo FLASH=$(cat /etc/mp716-upgrade/flash-gate)
echo POLICY=$(cat /etc/mp716-upgrade/upgrade-policy)
grep -qF etc/mp716-upgrade/uploaded.at /lib/upgrade/mp716-config.allow && echo UPLOAD_KEEP=1
grep -qF /etc/mp716-upgrade/uploaded.at /lib/upgrade/keep.d/mp716-admin 2>/dev/null && echo UPLOAD_KEEP_D=1
grep -q "upgrade_policy() == 'production' && firmware_flash_allowed()" /usr/share/mp716/upgrade-policy.uc && echo FACTORY_POLICY=1
/sbin/swconfig dev switch0 port 3 get link
grep -q firmware_publish_meta /usr/share/mp716/build-meta.uc && grep -q "record.provenance" /usr/share/mp716/build-meta.uc && echo UPLOAD_CONTRACT=1
'@
  $remote = $remote -replace "`r`n", "`n"
  $out = & $plink -batch -pw $Password -hostkey $HostKey "root@${RouterHost}" $remote 2>&1 | Out-String
  Write-Host $out
  if ($out -match 'WEB=([0-9.]+)' -and $Matches[1] -eq $ExpectedWeb) { Ok "Web $ExpectedWeb" } else { Bad "Web version (expect $ExpectedWeb)" }
  if ($out -match 'FW=([0-9.]+)' -and $Matches[1] -eq $ExpectedFw) { Ok "Firmware $ExpectedFw" } else { Bad "Firmware (expect $ExpectedFw)" }
  if ($out -match 'P0=LAN4') { Ok 'port-map P0=LAN4' } else { Bad 'port-map P0' }
  if ($out -match 'P3=LAN1') { Ok 'port-map P3=LAN1' } else { Bad 'port-map P3' }
  if ($out -match 'UPLOAD_CONTRACT=1') { Ok 'build-meta upload contract' } else { Bad 'build-meta' }
  if ($out -match 'UPLOAD_KEEP=1') { Ok 'uploaded.at in config allow' } else { Bad 'mp716-config.allow uploaded.at' }
  if ($out -match 'UPLOAD_KEEP_D=1') { Ok 'uploaded.at in keep.d' } else { Write-Host '[WARN] uploaded.at not in keep.d (升级后首启会 sync)' }
  if ($out -match 'FACTORY_POLICY=1') { Ok 'production factory recovery policy' } else { Bad 'upgrade-policy.uc factory' }
  if ($out -match 'FLASH=operator-approved' -and $out -match 'POLICY=production') { Ok 'lab production flash gate' } else { Bad 'flash gate / policy' }
  if ($out -match 'port:3 link:up') { Ok 'LAN1 switch P3 link up' } else { Write-Host '[WARN] P3 not link up (cable?)' }
}

python -m pytest "D:\goweb\src\openwrt\mp716-firmware-upgrade\tests\integration\test_native_admin_stage.py" -q --tb=no 2>&1 | Select-Object -Last 3
if ($LASTEXITCODE -eq 0) { Ok 'test_native_admin_stage' } else { Bad 'test_native_admin_stage' }

if ($fail -gt 0) {
  Write-Host "`n验收未通过: $fail 项（先修 PC 网络/热更/代码，勿打包）" -ForegroundColor Red
  exit 1
}
Write-Host '`n全部实验室验收通过，可进行 1.0.42 打包。' -ForegroundColor Green
exit 0