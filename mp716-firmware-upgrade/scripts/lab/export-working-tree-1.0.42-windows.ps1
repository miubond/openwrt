# Tar the current OpenWrt worktree (includes uncommitted fixes) for Linux MP716 1.0.42 build.
param(
  [string]$OutDir = (Join-Path $PSScriptRoot '..\..\build\MP716-1.0.42-incremental'),
  [switch]$IncludeWebDist
)
$ErrorActionPreference = 'Stop'
$FwRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$OpenwrtRoot = Split-Path $FwRoot -Parent
$version = (Get-Content (Join-Path $FwRoot 'config\firmware.version') -Raw).Trim()
if ($version -ne '1.0.42') { throw "Expected firmware.version 1.0.42, got $version" }

$OutDir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$archive = Join-Path $OutDir 'openwrt-working-tree-1.0.42.tar.gz'
if (Test-Path $archive) { Remove-Item -Force $archive }

# Keep the archive bounded: skip giant build trees and npm caches.
$exclude = @(
  '--exclude=mp716-firmware-upgrade/build',
  '--exclude=mp716-firmware-upgrade/web/node_modules'
)
if (-not $IncludeWebDist) {
  $exclude += '--exclude=mp716-firmware-upgrade/web/dist-openwrt'
}
$parent = Split-Path $OpenwrtRoot -Parent
$leaf = Split-Path $OpenwrtRoot -Leaf
Push-Location $parent
try {
  & tar.exe -czf $archive @exclude $leaf
  if ($LASTEXITCODE -ne 0) { throw "tar failed with exit $LASTEXITCODE" }
} finally {
  Pop-Location
}

$archiveHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
$checksumPath = "$archive.sha256"
[IO.File]::WriteAllText(
  $checksumPath,
  "$archiveHash  $(Split-Path -Leaf $archive)`n",
  [Text.Encoding]::ASCII
)

$linuxScript = Join-Path $PSScriptRoot 'incremental-production-1.0.42.sh'
Copy-Item $linuxScript (Join-Path $OutDir 'incremental-production-1.0.42.sh') -Force
$readme = @"
# MP716 1.0.42 — 工作区导出包

本机无法运行 OpenWrt 全量编译时，将 ``openwrt-working-tree-1.0.42.tar.gz`` 与 ``incremental-production-1.0.42.sh`` 拷到 **Linux 构建机**（需 ccache、Node 24、生产签名密钥目录）。

``````bash
mkdir -p ~/mp716-release-1042 && cd ~/mp716-release-1042
export MP716_RELEASE_DIR=~/mp716-release-1042
bash incremental-production-1.0.42.sh ./openwrt-working-tree-1.0.42.tar.gz
``````

请同时复制 ``openwrt-working-tree-1.0.42.tar.gz.sha256``。Linux 脚本会校验归档哈希、从归档根目录解包，并把该 SHA-256 写入发布清单的 ``source_snapshot_sha256``。

产物目录: ``~/mp716-release-1042/signed/``（``MP716-1.0.42.bin``、``SHA256SUMS``、``build-manifest.json``）。

Windows 一键准备：``powershell -File mp716-firmware-upgrade/scripts/lab/local-pack-1.0.42-windows.ps1``（会 ``npm run build:openwrt``、复制 ``dist-openwrt``、导出本 tar）。Linux 构建将优先使用 tarball 内 ``openwrt_system/dist-openwrt``（``MP716_WEB_DIST_SOURCE``）。
"@
Set-Content -Path (Join-Path $OutDir 'README.md') -Value $readme -Encoding utf8
Write-Host "ARCHIVE $archive"
Write-Host "SIZE_MB $([math]::Round((Get-Item $archive).Length / 1MB, 1))"
Write-Host "SOURCE_SNAPSHOT_SHA256 $archiveHash"
Write-Host "CHECKSUM $checksumPath"
Write-Host "READY $OutDir"
