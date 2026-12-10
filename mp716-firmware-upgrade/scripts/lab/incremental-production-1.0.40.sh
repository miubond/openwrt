#!/bin/bash
# 增量生产包：复用本机 OpenWrt 工具链缓存，只重打 LAN sysupgrade + RAM initramfs（勿改内核/DTS）。
# 在 Linux 构建 VM 上运行（与 mp716-release-1039 相同环境）。
set -euo pipefail
version=1.0.40
release="${MP716_RELEASE_DIR:-$HOME/mp716-release-1040}"
signer="${MP716_SIGNER_DIR:-$HOME/.local/share/mp716-release-keys/production-20261202}"
public_digest=6d88abb289b3c44cbfd8c101a59dfeb60386dc74a9ddde10c2f1869a6cb7e3ef
cache="${MP716_OPENWRT_CACHE:-$HOME/.cache/mp716-firmware/312b16a9b9c6d4a90bf6bda56b31cead977359eae7d987a9374309d5f6f43f2d}"
tree="$cache/openwrt"
source="${1:?Path to mp716-firmware-upgrade source tree or .tar.gz required}"

trap 'status=$?; printf "%s\n" "$status" > "$release/build.exit"' EXIT
umask 022
export PATH="/opt/mp716-node-24.22.1/bin:${PATH:-/usr/bin}"
export PYTHONUNBUFFERED=1 MP716_REQUIRE_UCODE_COMPILE=1 JOBS=6
export MP716_CCACHE_DIR="${MP716_CCACHE_DIR:-$HOME/mp716-ccache}"
export CCACHE_COMPILERCHECK=content CCACHE_MAXSIZE=2G MP716_USE_PINNED_FEEDS=1
export npm_config_prefer_offline=true
unset MP716_FACTORY_ROOT_PASSWORD_HASH MP716_FACTORY_WEB_PASSWORD_HASH

mkdir -p "$release"
test ! -e "$release/source"
if [ -f "$source" ]; then
	mkdir -p "$release/source"
	tar -xzf "$source" -C "$release/source"
elif [ -d "$source/mp716-firmware-upgrade" ]; then
	cp -a "$source" "$release/"
else
	mkdir -p "$release/source"
	cp -a "$source" "$release/source/mp716-firmware-upgrade"
fi
cd "$release/source/mp716-firmware-upgrade"
commit=$(git rev-parse HEAD)
test "$(cat config/firmware.version)" = "$version"
printf '%s  %s\n' "$public_digest" "$signer/upgrade.pub" | sha256sum -c -
test -s "$signer/signing.key"
export MP716_PRODUCTION_PUBLIC_KEY="$signer/upgrade.pub"
export SOURCE_DATE_EPOCH=$(git show -s --format=%ct "$commit")
export GITHUB_SHA="$commit"
mkdir -p build/target-images build/ram-images build/ci-logs
printf '{"format":"unified-bin","firmware_source_commit":"%s","firmware_version":"%s"}\n' "$commit" "$version" > build/release-request.json
web_version=$(node -p 'require("./web/package.json").version')
sed -e "s/^installed_custom_firmware=.*/installed_custom_firmware=$version/" \
    -e "s/^web_ui=.*/web_ui=$web_version/" config/production-device.profile > build/target-device.profile
sed "s/^web_ui=.*/web_ui=$web_version/" config/production-device.profile > build/ram-device.profile
bash scripts/build-release-web.sh
export MP716_WEB_RELEASE_REPORT="$PWD/build/web-release-check.json"
exec 9>"$cache/build.lock"
flock -n 9
test -s "$cache/toolchain-verified"
test "$(git -C "$tree" rev-parse HEAD)" = "$(cat config/openwrt.commit)"
test "$(git -C "$tree/feeds/packages" rev-parse HEAD)" = 093d551675b1119a06ef224d419905e8d6b2af1a
build_variant() {
  local mode="$1" kind="$2" profile="$3" out="$4" files="$5" saved
  saved=$(mktemp -d "$release/cache-$kind.XXXXXX")
  if [ -s "$tree/.config" ]; then make -C "$tree" clean; fi
  for item in "$tree/files" "$tree/package/mp716-sysupgrade" "$tree/bin/targets/ramips/mt76x8"; do
    [ -e "$item" ] && mv -- "$item" "$saved/$(basename "$item")"
  done
  git -C "$tree" restore -- target/linux/ramips/image/mt76x8.mk
  bash scripts/build-openwrt-test.sh "$mode" web/dist-openwrt "$tree" "$profile" "$out" \
    2>&1 | tee "build/ci-logs/$kind.log"
  python3 scripts/check-native-vpn-plugin.py --openvpn-wireguard --openwrt-tree "$tree" \
    --output "$out" --image-type "$kind" --report "$out/vpn-plugin-abi-report.json"
  (cd "$out" && sha256sum -c SHA256SUMS)
}
build_variant --lan-candidate sysupgrade build/target-device.profile build/target-images rootfs-files.txt
build_variant --ram-web initramfs build/ram-device.profile build/ram-images initramfs-files.txt
flock -u 9
python3 -B scripts/stage-production-release.py --inputs build \
  --public-key "$signer/upgrade.pub" --private-key "$signer/signing.key" \
  --output "$release/signed" --unified-candidate
(cd "$release/signed" && sha256sum --check SHA256SUMS)
printf 'MP716 %s signed → %s/signed/MP716-%s.bin\n' "$version" "$release" "$version"