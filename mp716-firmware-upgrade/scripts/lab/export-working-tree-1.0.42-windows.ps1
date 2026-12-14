# Tar the current OpenWrt worktree (includes uncommitted fixes) for Linux MP716 1.0.42 build.
param(
  [string]$OpenwrtRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path,
  [string]$OutDir = (Join-Path $PSScriptRoot '..\..\build\MP716-1.0.42-incremental')
)
$ErrorActionPreference = 'Stop'
$FwRoot = Join-Path $OpenwrtRoot 'mp716-firmware-upgrade'
$version = (Get-Content (Join-Path $FwRoot 'config\firmware.version') -Raw).Trim()
if ($version -ne '1.0.42') { throw "Expected firmware.version 1.0.42, got $version" }

$OutDir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$archive = Join-Path $OutDir 'openwrt-working-tree-1.0.42.tar.gz'
if (Test-Path $archive) { Remove-Item -Force $archive }

# Keep the archive bounded: skip giant build trees and npm caches.
$exclude = @(
  '--exclude=mp716-firmware-upgrade/build',
  '--exclude=mp716-firmware-upgrade/web/node_modules',
  '--exclude=mp716-firmware-upgrade/web/dist-openwrt',
  '--exclude=openwrt_system/node_modules',
  '--exclude=openwrt_system/dist-openwrt',
  '--exclude=.git/objects/pack'
)
$parent = Split-Path $OpenwrtRoot -Parent
$leaf = Split-Path $OpenwrtRoot -Leaf
Push-Location $parent
try {
  & tar.exe -czf $archive @exclude $leaf
  if ($LASTEXITCODE -ne 0) { throw "tar failed with exit $LASTEXITCODE" }
} finally {
  Pop-Location
}

$linuxScript = Join-Path $PSScriptRoot 'incremental-production-1.0.42.sh'
Copy-Item $linuxScript (Join-Path $OutDir 'incremental-production-1.0.42.sh') -Force
$readme = @"
# MP716 1.0.42 — 工作区导出包

本机无法运行 OpenWrt 全量编译时，将 ``openwrt-working-tree-1.0.42.tar.gz`` 与 ``incremental-production-1.0.42.sh`` 拷到 **Linux 构建机**（需 ccache、Node 24、生产签名密钥目录）。

``````bash
mkdir -p ~/mp716-release-1042 && cd ~/mp716-release-1042
tar xzf openwrt-working-tree-1.0.42.tar.gz
export MP716_RELEASE_DIR=~/mp716-release-1042
bash incremental-production-1.0.42.sh ./openwrt
``````

产物目录: ``~/mp716-release-1042/signed/``（``MP716-1.0.42.bin``、``SHA256SUMS``、``build-manifest.json``）。

构建前请在 ``openwrt_system`` 提交并运行 ``python scripts/sync-web-reference.py --source ../openwrt_system``，或保证 ``web/`` 快照已含 **Web 0.2.27**。
"@
Set-Content -Path (Join-Path $OutDir 'README.md') -Value $readme -Encoding utf8
Write-Host "ARCHIVE $archive"
Write-Host "SIZE_MB $([math]::Round((Get-Item $archive).Length / 1MB, 1))"
Write-Host "READY $OutDir"