#!/bin/bash
# Build MP716 1.0.42 LAN+RAM images and production-signed unified BIN on Linux.
set -euo pipefail
version=1.0.42
release="${MP716_RELEASE_DIR:-$HOME/mp716-release-1042}"
signer="${MP716_SIGNER_DIR:-$HOME/.local/share/mp716-release-keys/production-20261202}"
public_digest=6d88abb289b3c44cbfd8c101a59dfeb60386dc74a9ddde10c2f1869a6cb7e3ef
source="${1:?Path to a Git checkout or exported source .tar.gz required}"

mkdir -p "$release"
release=$(cd "$release" && pwd -P)
exec 8>"$release/release.lock"
flock -n 8
trap 'status=$?; printf "%s\n" "$status" > "$release/build.exit"' EXIT
if [ -e "$release/signed" ]; then
	echo "Signed package already exists. Set MP716_RELEASE_DIR for a new release." >&2
	exit 1
fi
umask 022
export PATH="/opt/mp716-node-24.22.1/bin:${PATH:-/usr/bin}"
export PYTHONUNBUFFERED=1 MP716_REQUIRE_UCODE_COMPILE=1 JOBS="${JOBS:-6}"
export MP716_CCACHE_DIR="${MP716_CCACHE_DIR:-$HOME/mp716-ccache}"
export CCACHE_COMPILERCHECK=content CCACHE_MAXSIZE=2G MP716_USE_PINNED_FEEDS=1
export npm_config_prefer_offline=true
if [ -d "$source/mp716-firmware-upgrade/config" ] && [ -f "$source/mp716-firmware-upgrade/config/firmware.version" ]; then
	checkout=$(cd "$source" && pwd -P)
	source_snapshot_sha256="${MP716_SOURCE_SNAPSHOT_SHA256:-}"
elif [ -f "$source" ]; then
	source_archive="$(cd "$(dirname "$source")" && pwd -P)/$(basename "$source")"
	checksum_file="$source_archive.sha256"
	if [ ! -f "$checksum_file" ]; then
		echo "Missing source checksum file: $checksum_file" >&2
		exit 1
	fi
	read -r expected_snapshot _ < "$checksum_file"
	actual_snapshot=$(sha256sum "$source_archive" | awk '{print $1}')
	if [[ ! "$expected_snapshot" =~ ^[0-9a-f]{64}$ ]] || [ "$actual_snapshot" != "$expected_snapshot" ]; then
		echo 'Source archive SHA-256 mismatch' >&2
		exit 1
	fi
	source_snapshot_sha256="$actual_snapshot"
	checkout=$(mktemp -d "$release/source.XXXXXX")
	tar -xzf "$source_archive" --strip-components=1 -C "$checkout"
else
	echo "Source must be a checkout directory or exported .tar.gz: $source" >&2
	exit 1
fi
if [[ ! "${source_snapshot_sha256:-}" =~ ^[0-9a-f]{64}$ ]]; then
	echo 'Set MP716_SOURCE_SNAPSHOT_SHA256 when building directly from a checkout.' >&2
	exit 1
fi
signer=$(cd "$signer" && pwd -P)
cd "$checkout/mp716-firmware-upgrade"
if [ -f "$checkout/mp716-firmware-upgrade/web/dist-openwrt/index.html" ]; then
	export MP716_WEB_DIST_SOURCE="$checkout/mp716-firmware-upgrade/web/dist-openwrt"
elif [ -f "$checkout/openwrt_system/dist-openwrt/index.html" ]; then
	export MP716_WEB_DIST_SOURCE="$checkout/openwrt_system/dist-openwrt"
fi
commit=$(git rev-parse HEAD)
test "$(cat config/firmware.version)" = "$version"
printf '%s  %s\n' "$public_digest" "$signer/upgrade.pub" | sha256sum -c -
test -s "$signer/signing.key"
export MP716_PRODUCTION_PUBLIC_KEY="$signer/upgrade.pub"
SOURCE_DATE_EPOCH=$(git show -s --format=%ct "$commit")
export SOURCE_DATE_EPOCH
export GITHUB_SHA="$commit"
mkdir -p build
printf '{"format":"unified-bin","firmware_source_commit":"%s","firmware_version":"%s","source_snapshot_sha256":"%s"}\n' \
	"$commit" "$version" "$source_snapshot_sha256" > build/release-request.json
bash scripts/build-ci-images.sh
python3 -B scripts/stage-production-release.py --inputs build \
  --public-key "$signer/upgrade.pub" --private-key "$signer/signing.key" \
  --output "$release/signed" --unified-candidate
(cd "$release/signed" && sha256sum --check SHA256SUMS)
printf 'MP716 %s signed → %s/signed/MP716-%s.bin\n' "$version" "$release" "$version"
