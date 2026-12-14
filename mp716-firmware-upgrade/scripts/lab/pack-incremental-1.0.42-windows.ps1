# Export OpenWrt tree Git snapshot for Linux production build (MP716 1.0.42).
param(
  [string]$OutDir = (Join-Path $PSScriptRoot '..\..\build\MP716-1.0.42-incremental'),
  [switch]$AllowDirty
)
$ErrorActionPreference = 'Stop'
$FwRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$OpenwrtRoot = (Resolve-Path (Join-Path $FwRoot '..')).Path

function Invoke-Checked([string]$Executable) {
  & $Executable @args
  if ($LASTEXITCODE -ne 0) { throw "$Executable exited with status $LASTEXITCODE" }
}

$version = (Get-Content (Join-Path $FwRoot 'config\firmware.version') -Raw).Trim()
if ($version -ne '1.0.42') { throw "config/firmware.version must be 1.0.42 (got $version)" }
if (-not $AllowDirty) {
  git -C $OpenwrtRoot diff --quiet HEAD -- mp716-firmware-upgrade
  if ($LASTEXITCODE -ne 0) { throw 'Commit firmware changes first, or pass -AllowDirty for a local-only export.' }
}
$commit = Invoke-Checked git -C $OpenwrtRoot rev-parse HEAD
$OutDir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$staging = (New-Item -ItemType Directory -Path (Join-Path $OutDir ([guid]::NewGuid().ToString()))).FullName
$archiveName = "mp716-source-$($commit.Substring(0, 10)).tar.gz"
try {
  $gitData = Join-Path $staging 'source.git'
  Invoke-Checked git init --bare --quiet --template= $gitData
  Invoke-Checked git -C $gitData fetch --quiet --depth=1 --no-tags $OpenwrtRoot "$($commit):refs/heads/release"
  Invoke-Checked git -C $gitData symbolic-ref HEAD refs/heads/release
  $entries = @('HEAD', 'objects', 'refs')
  if (Test-Path (Join-Path $gitData 'shallow')) { $entries += 'shallow' }
  Invoke-Checked tar.exe --format=ustar -czf (Join-Path $staging $archiveName) -C $gitData @entries
  Move-Item -LiteralPath (Join-Path $staging $archiveName) -Destination (Join-Path $OutDir $archiveName) -Force
} finally {
  $resolved = (Resolve-Path -LiteralPath $staging).Path
  if ([IO.Path]::GetDirectoryName($resolved) -eq $OutDir) {
    Remove-Item -Recurse -Force -LiteralPath $resolved
  }
}
$linuxScript = 'incremental-production-1.0.42.sh'
$sourceScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot $linuxScript))
[IO.File]::WriteAllText((Join-Path $OutDir $linuxScript), $sourceScript.Replace("`r`n", "`n"))
@"
# MP716 $version 生产构建输入

- 固件版本: $version
- Web: 同步自 openwrt_system（上传时间 0.2.27 等）
- OpenWrt 提交: $commit

## Linux 构建机

将本目录的 ``$archiveName`` 与 ``$linuxScript`` 拷到构建机同一目录后执行：

``````bash
export MP716_RELEASE_DIR=~/mp716-release-1042
bash $linuxScript $archiveName
``````

产物: ```$MP716_RELEASE_DIR/signed/MP716-$version.bin`` 及 ``SHA256SUMS`` / ``build-manifest.json``。

实验室刷写前确认 ``build-manifest.json`` 中 ``web_version`` 为 **0.2.27**。
"@ | Set-Content -Path (Join-Path $OutDir 'README.md') -Encoding utf8

Write-Host "READY $OutDir"