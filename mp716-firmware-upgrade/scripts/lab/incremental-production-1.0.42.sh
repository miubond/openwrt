#!/bin/bash
# Build MP716 1.0.42 LAN+RAM images and production-signed unified BIN on Linux.
set -euo pipefail
version=1.0.42
release="${MP716_RELEASE_DIR:-$HOME/mp716-release-1042}"
signer="${MP716_SIGNER_DIR:-$HOME/.local/share/mp716-release-keys/production-20261202}"
public_digest=6d88abb289b3c44cbfd8c101a59dfeb60386dc74a9ddde10c2f1869a6cb7e3ef
source="${1:?Path to a Git checkout or Windows source archive required}"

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
elif [ -f "$source" ]; then
	checkout=$(mktemp -d "$release/source.XXXXXX")
	git -C "$checkout" init -q --template=
	tar -mxzf "$source" -C "$checkout/.git"
	git -C "$checkout" reset --quiet --hard HEAD
else
	checkout=$(mktemp -d "$release/source.XXXXXX")
	repo=$(git -C "$source" rev-parse --show-toplevel)
	git clone --quiet --no-hardlinks --local "$repo" "$checkout"
fi
signer=$(cd "$signer" && pwd -P)
cd "$checkout/mp716-firmware-upgrade"
commit=$(git rev-parse HEAD)
test "$(cat config/firmware.version)" = "$version"
printf '%s  %s\n' "$public_digest" "$signer/upgrade.pub" | sha256sum -c -
test -s "$signer/signing.key"
export MP716_PRODUCTION_PUBLIC_KEY="$signer/upgrade.pub"
SOURCE_DATE_EPOCH=$(git show -s --format=%ct "$commit")
export SOURCE_DATE_EPOCH
export GITHUB_SHA="$commit"
mkdir -p build
printf '{"format":"unified-bin","firmware_source_commit":"%s","firmware_version":"%s"}\n' "$commit" "$version" > build/release-request.json
bash scripts/build-ci-images.sh
python3 -B scripts/stage-production-release.py --inputs build \
  --public-key "$signer/upgrade.pub" --private-key "$signer/signing.key" \
  --output "$release/signed" --unified-candidate
(cd "$release/signed" && sha256sum --check SHA256SUMS)
printf 'MP716 %s signed → %s/signed/MP716-%s.bin\n' "$version" "$release" "$version"