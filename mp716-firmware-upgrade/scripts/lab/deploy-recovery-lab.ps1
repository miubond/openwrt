# 实验室：推送 Recovery Supervisor + 依赖 ucode，并重编译 / 重启 mp716-admin
param(
  [string]$RouterHost = $(if ($env:ROUTER_HOST) { $env:ROUTER_HOST } else { '192.168.199.1' }),
  [switch]$SkipWeb,
  [switch]$SkipConnectivityCheck
)

$ErrorActionPreference = 'Stop'
$RamWeb = (Resolve-Path (Join-Path $PSScriptRoot '..\..\integration\ram-web')).Path
$PushRaw = Join-Path $PSScriptRoot '..\ssh-push-raw.py'
$plink = 'C:\Program Files\PuTTY\plink.exe'
$pwd = $env:ROUTER_SSH_PASSWORD
if (-not $pwd) { $pwd = $env:ROUTER_ROOT_PASSWORD }
if (-not $pwd) { throw 'Set $env:ROUTER_SSH_PASSWORD' }

function Push-RawFile {
  param([string]$LocalPath, [string]$RemotePath, [string]$Mode = '644', [switch]$Text)
  $pyArgs = @($PushRaw, $RouterHost, $LocalPath, $RemotePath, '--mode', $Mode)
  if ($Text) { $pyArgs += '--text' }
  & python @pyArgs
  if ($LASTEXITCODE -ne 0) { throw "ssh push failed: $RemotePath" }
}

if (-not $SkipConnectivityCheck) {
  if (-not (Test-Connection -ComputerName $RouterHost -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
    Write-Warning "Ping $RouterHost 失败。可先运行: scripts\lab\fix-lab-lan-ethernet.ps1"
    throw "路由器不可达: $RouterHost"
  }
  try {
    $pre = Invoke-RestMethod -Uri "http://${RouterHost}/cgi-bin/mp716/auth/prelogin" -TimeoutSec 8
    if (-not $pre.ok) { throw 'prelogin not ok' }
    Write-Host "prelogin OK firmware=$($pre.data.firmwareVersion)"
  } catch {
    throw "非自研 Native 栈或 Web 未就绪: $($_.Exception.Message)"
  }
}

$recoveryFiles = @(
  'recovery-supervisor.uc', 'admin-tick.uc', 'dispatch.uc', 'native-routes.json',
  'admin-state.uc', 'firmware-job.uc', 'firmware-apply.uc', 'factory-recovery.uc', 'system-admin.uc'
)
foreach ($f in $recoveryFiles) {
  $p = Join-Path $RamWeb $f
  if (-not (Test-Path $p)) { throw "Missing $p" }
  $mode = if ($f -match '\.sh$') { '755' } else { '644' }
  Push-RawFile -LocalPath $p -RemotePath "/usr/share/mp716/$f" -Mode $mode -Text
  Write-Host "pushed $f"
}

if (-not $SkipWeb) {
  $deploy = Join-Path $PSScriptRoot '..\deploy-admin.ps1'
  & $deploy -RouterHost $RouterHost -KeepLaboratoryPolicy
}

$hk = $env:ROUTER_SSH_HOSTKEY
if (-not $hk) { $hk = 'SHA256:BFzYnw32f0pKGxoWYF5GFK1+l+764s+JxGUp+yzf3w8' }
$remote = @'
set -e
mkdir -p /etc/mp716
touch /etc/mp716/allow-factory-recovery
chmod 644 /etc/mp716/allow-factory-recovery
grep -qxF /etc/mp716/allow-factory-recovery /lib/upgrade/keep.d/mp716-admin 2>/dev/null || \
  echo /etc/mp716/allow-factory-recovery >> /lib/upgrade/keep.d/mp716-admin
sh /usr/share/mp716/mp716-ucode-compile.sh 2>/dev/null || true
/etc/init.d/mp716-admin restart 2>/dev/null || true
sleep 2
/usr/bin/ucode -e "import { recovery_supervisor_tick } from '/usr/share/mp716/recovery-supervisor.uc'; recovery_supervisor_tick();" 2>/dev/null || true
wget -qO- http://127.0.0.1/cgi-bin/mp716/system/recovery/status 2>/dev/null | head -c 400 || echo NO_STATUS_API
echo DEPLOY_RECOVERY_OK
'@
$remote = $remote -replace "`r`n", "`n"
& $plink -ssh "root@$RouterHost" -pw $pwd -hostkey $hk -batch $remote
Write-Host "Done. 下一步: scripts\lab\run-recovery-fault-injection-lab.ps1 -RouterHost $RouterHost"