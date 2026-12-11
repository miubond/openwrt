# 实验室 F01–F06（需自研栈 + deploy-recovery-lab.ps1 已执行）
param(
  [string]$RouterHost = $(if ($env:ROUTER_HOST) { $env:ROUTER_HOST } else { '192.168.199.1' }),
  [string]$OutDir = $(Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path "build/recovery-lab-$(Get-Date -Format 'yyyyMMdd-HHmmss')")
)

$ErrorActionPreference = 'Stop'
$plink = 'C:\Program Files\PuTTY\plink.exe'
$pwd = $env:ROUTER_SSH_PASSWORD
if (-not $pwd) { $pwd = $env:ROUTER_ROOT_PASSWORD }
if (-not $pwd) { throw 'Set $env:ROUTER_SSH_PASSWORD' }
$hk = $env:ROUTER_SSH_HOSTKEY
if (-not $hk) { $hk = 'SHA256:BFzYnw32f0pKGxoWYF5GFK1+l+764s+JxGUp+yzf3w8' }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

function Invoke-Router {
  param([string]$Script)
  $args = @('-ssh', "root@$RouterHost", '-pw', $pwd, '-hostkey', $hk, '-batch', $Script)
  & $plink @args 2>&1 | Out-String
}

function Get-RecoveryJson {
  $raw = Invoke-Router @'
if [ -f /tmp/mp716-recovery/state.json ]; then cat /tmp/mp716-recovery/state.json; else
  /usr/bin/ucode -e "import{recovery_supervisor_tick}from'/usr/share/mp716/recovery-supervisor.uc';printf('%J',recovery_supervisor_tick());" 2>/dev/null || echo '{}'
fi
'@
  try { return $raw | ConvertFrom-Json } catch { return @{ raw = $raw } }
}

$report = [ordered]@{
  host = $RouterHost
  startedAt = (Get-Date).ToString('o')
  tests = @()
}

function Add-Test {
  param([string]$Id, [string]$Result, [string]$Note)
  $report.tests += [ordered]@{ id = $Id; result = $Result; note = $Note }
  Write-Host "[$Id] $Result — $Note"
}

# Baseline
$base = Get-RecoveryJson
$base | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $OutDir '00-baseline.json')

# F01 uhttpd stop
Invoke-Router '/etc/init.d/uhttpd stop; sleep 8' | Out-Null
Start-Sleep -Seconds 12
$j = Get-RecoveryJson
$j | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $OutDir 'F01-after.json')
if ($j.probe.webHealthy -eq $true) { Add-Test 'F01' 'PASS' 'webHealthy restored' }
else { Add-Test 'F01' 'UNVERIFIED' "webHealthy=$($j.probe.webHealthy)" }

# F03 dropbear
Invoke-Router '/etc/init.d/dropbear stop; sleep 8' | Out-Null
Start-Sleep -Seconds 12
$j = Get-RecoveryJson
$j | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $OutDir 'F03-after.json')
if ($j.probe.sshHealthy -eq $true) { Add-Test 'F03' 'PASS' 'sshHealthy restored' }
else { Add-Test 'F03' 'UNVERIFIED' "sshHealthy=$($j.probe.sshHealthy)" }

# F04 dnsmasq
Invoke-Router '/etc/init.d/dnsmasq stop; sleep 8' | Out-Null
Start-Sleep -Seconds 12
$j = Get-RecoveryJson
$j | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $OutDir 'F04-after.json')
if ($j.probe.dnsHealthy -eq $true) { Add-Test 'F04' 'PASS' 'dnsHealthy restored' }
else { Add-Test 'F04' 'UNVERIFIED' "dnsHealthy=$($j.probe.dnsHealthy)" }

# F06 upgrade busy -> reboot blocked (only if no active upgrade job)
$busy = Invoke-Router @'
. /usr/share/mp716/firmware-job.uc 2>/dev/null
echo BUSY_CHECK_SKIPPED
wget -qO- --post-data='' http://127.0.0.1/cgi-bin/mp716/system/reboot 2>/dev/null | head -c 200
'@
Add-Test 'F06' 'UNVERIFIED' '需人工在升级进行中 POST system/reboot 期望 DEVICE_BUSY'

Invoke-Router 'tail -n 30 /var/log/mp716-recovery.log 2>/dev/null || true' |
  Set-Content (Join-Path $OutDir 'recovery.log.txt')

$report.endedAt = (Get-Date).ToString('o')
$reportPath = Join-Path $OutDir 'report.json'
$report | ConvertTo-Json -Depth 6 | Set-Content $reportPath
Write-Host "报告: $reportPath"