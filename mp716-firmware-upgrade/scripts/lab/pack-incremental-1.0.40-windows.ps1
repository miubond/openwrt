# 在 Windows 上导出已提交的 1.0.40 源码供 Linux 构建。
param(
  [string]$OutDir = (Join-Path $PSScriptRoot '..\..\build\MP716-1.0.40-incremental')
)
$ErrorActionPreference = 'Stop'
$FwRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$OpenwrtRoot = (Resolve-Path (Join-Path $FwRoot '..')).Path

function Invoke-Checked([string]$Executable) {
  & $Executable @args
  if ($LASTEXITCODE -ne 0) { throw "$Executable exited with status $LASTEXITCODE" }
}

$version = (Get-Content (Join-Path $FwRoot 'config\firmware.version') -Raw).Trim()
if ($version -ne '1.0.40') { throw "config/firmware.version must be 1.0.40 (got $version)" }
git -C $OpenwrtRoot diff --quiet HEAD -- mp716-firmware-upgrade
if ($LASTEXITCODE -ne 0) { throw 'Commit all tracked firmware changes before exporting a release.' }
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
$linuxScript = 'incremental-production-1.0.40.sh'
$sourceScript = [IO.File]::ReadAllText((Join-Path $PSScriptRoot $linuxScript))
[IO.File]::WriteAllText((Join-Path $OutDir $linuxScript), $sourceScript.Replace("`r`n", "`n"))
@"
# MP716 $version 构建输入

源码提交 $commit

将归档和 Linux 脚本复制到构建机的同一目录。脚本从该提交构建 Web 和固件。

    bash $linuxScript $archiveName

签名并完成离线验签的 BIN 输出到 ~/mp716-release-1040/signed/。
"@ | Set-Content -Path (Join-Path $OutDir 'README.md') -Encoding utf8

Write-Host "READY $OutDir"
