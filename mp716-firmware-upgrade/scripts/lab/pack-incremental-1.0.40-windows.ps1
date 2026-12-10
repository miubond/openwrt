# 在 Windows 上准备 1.0.40 增量构建输入（实际打 squashfs 须在 Linux VM 跑 incremental-production-1.0.40.sh）
param(
  [string]$OutDir = (Join-Path $PSScriptRoot '..\..\build\MP716-1.0.40-incremental')
)
$ErrorActionPreference = 'Stop'
$FwRoot = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$OpenwrtRoot = Resolve-Path (Join-Path $FwRoot '..')
Set-Location $FwRoot

$version = (Get-Content config\firmware.version -Raw).Trim()
if ($version -ne '1.0.40') { throw "config/firmware.version must be 1.0.40 (got $version)" }

if (-not (Test-Path web\dist-openwrt\index.html)) {
  throw 'Run: cd web && npm run build:openwrt'
}
python scripts/build_host.py
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$commit = git -C $OpenwrtRoot rev-parse --short HEAD
$archive = Join-Path $OutDir "mp716-firmware-upgrade-$commit.tar.gz"
git -C $OpenwrtRoot archive -o $archive HEAD:mp716-firmware-upgrade
$distZip = Join-Path $OutDir 'web-dist-openwrt.zip'
if (Test-Path web\dist-openwrt) {
  Compress-Archive -Path web\dist-openwrt\* -DestinationPath $distZip -Force
}
Copy-Item scripts\lab\incremental-production-1.0.40.sh $OutDir -Force
@"
# MP716 $version 增量包（Windows 侧已准备）

- 源码归档: $(Split-Path $archive -Leaf) @ $commit
- Web dist: web-dist-openwrt.zip（解压到 source/mp716-firmware-upgrade/web/dist-openwrt）
- firmware: $version / web $(node -p "require('./web/package.json').version")

## Linux VM（与 1.0.39 相同 OpenWrt 工具链缓存）

``````sh
mkdir -p ~/mp716-release-1040/source
tar -xzf mp716-firmware-upgrade-$commit.tar.gz -C ~/mp716-release-1040/source
unzip -q web-dist-openwrt.zip -d ~/mp716-release-1040/source/mp716-firmware-upgrade/web/dist-openwrt
bash incremental-production-1.0.40.sh ~/mp716-release-1040/source
cp ~/mp716-release-1040/signed/MP716-$version.bin .
``````
"@ | Set-Content -Path (Join-Path $OutDir 'README.md') -Encoding utf8

Write-Host "READY $OutDir"
Write-Host "compiled_inputs_sha256=$(python -c \"import importlib.util; s=importlib.util.spec_from_file_location('p','scripts/imagebuilder-pin.py'); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); print(m.base_digest())\")"