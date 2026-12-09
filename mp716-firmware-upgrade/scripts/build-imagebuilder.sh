#!/bin/bash
# Rebuild the complete sysupgrade payload without compiling a kernel or toolchain.
set -euo pipefail
umask 022
project=$(cd "$(dirname "$0")/.." && pwd -P)
inputs=$(realpath -e "${1:?Image Builder artifact directory required}")
expected=${2:?Image Builder manifest SHA256 required}
output=$(realpath -m "${3:?Output directory required}")
mkdir -p "$output"
[ -z "$(ls -A "$output")" ] || { echo "Use an empty output directory" >&2; exit 1; }
cd "$project"
archive=$(python3 scripts/imagebuilder-pin.py verify "$inputs" "$expected")
bash scripts/build-release-web.sh
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
tar --zstd -xf "$archive" -C "$work"
shopt -s nullglob
trees=("$work"/openwrt-imagebuilder-*/)
[ "${#trees[@]}" -eq 1 ]
tree=${trees[0]%/}
config="$inputs/openwrt.config"
grep -Fxq 'CONFIG_TARGET_ramips_mt76x8_DEVICE_yunxm_mp716=y' "$config"
grep -Fxq 'CONFIG_IB_STANDALONE=y' "$config"
grep -Fxq 'CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=256' "$config" || {
  echo 'Use an MP716 Image Builder exported with 256 KiB SquashFS blocks.' >&2
  exit 1
}
if grep -Eq '^CONFIG_PACKAGE_(strongswan([^=]*)|xl2tpd|pptpd|ppp-mod-(pptp|pppol2tp))=y$' "$config"; then
  echo 'This Image Builder uses the old VPN profile; use a builder for the OpenVPN/WireGuard image.' >&2
  exit 1
fi
grep -Fxq 'Target-Profile: DEVICE_yunxm_mp716' "$tree/.targetinfo"
grep -Fxq 'Target-Profile-SupportedDevices: yunxm,mp716' "$tree/.targetinfo"
# Upstream Image Builder filters explicitly selected non-default/broken device
# recipes again during image installation. Enable only MP716 in this extracted
# copy. The original recipe, kernel, DTB, and exported archive stay unchanged.
recipe="$tree/target/linux/ramips/image/yunxm_mp716.mk"
grep -Fxq '  BROKEN := y' "$recipe"
grep -Fxq '  DEFAULT := n' "$recipe"
sed -i -e 's/^  BROKEN := y$/  BROKEN := n/' -e 's/^  DEFAULT := n$/  DEFAULT := y/' "$recipe"
# Some CONFIG_PACKAGE_* entries are Kconfig options within a package.
packages=$(awk '
  FNR == NR { if ($1 == "Package:") available[$2] = 1; next }
  /^CONFIG_PACKAGE_[A-Za-z0-9_+.-]+=y$/ {
    name = $0
    sub(/^CONFIG_PACKAGE_/, "", name)
    sub(/=y$/, "", name)
    if (name in available) print name
  }
' "$tree/.packageinfo" "$config" | paste -sd ' ' -)
test -n "$packages"
overlay="$work/files"
unset MP716_CI_SIGNING_KEY
python3 scripts/prepare-ci-test-key.py --output "$work/keys"
python3 integration/ram-web/stage.py integration/ram-web/web-input.zip "$overlay" \
  --web-dist web/dist-openwrt --test-public-key "$work/keys/upgrade.pub"
install -D -m 0755 integration/ram-web/03_mp716_ram_web "$overlay/etc/board.d/03_mp716_ram_web"
bash scripts/write-release-upgrade-policy-overlay.sh "$overlay"
version=$(cat config/firmware.version)
web_version=$(node -p 'require("./web/package.json").version')
sed -e "s/^installed_custom_firmware=.*/installed_custom_firmware=$version/" \
    -e "s/^web_ui=.*/web_ui=$web_version/" config/test-device.profile > "$overlay/etc/mp716-upgrade/device.profile"
repositories=("$tree"/repositories*)
if [ "${#repositories[@]}" -gt 0 ] && grep -qsE '^[[:space:]]*([^#]*[[:space:]])?https?://' "${repositories[@]}"; then
  echo "Expected a standalone builder with local package repositories only" >&2
  exit 1
fi
# Standalone APK builders have an explicit local index but no feed list.
# apk still expects the repositories-file passed by the OpenWrt Makefile.
if grep -Fxq 'CONFIG_USE_APK=y' "$config" && [ ! -e "$tree/repositories" ]; then
  : > "$tree/repositories"
fi
make -C "$tree" image PROFILE=yunxm_mp716 PROFILE_NAMES=DEVICE_yunxm_mp716 PACKAGES="$packages" FILES="$overlay" \
  DISABLED_SERVICES=openvpn BIN_DIR="$work/images" \
  2>&1 | tee "$output/imagebuilder.log"
images=("$work"/images/*-yunxm_mp716-squashfs-sysupgrade.bin)
[ "${#images[@]}" -eq 1 ]
image="$output/${images[0]##*/}"
cp "${images[0]}" "$image"
cp "$config" "$output/openwrt.config"
cp "$inputs/imagebuilder-manifest.json" "$output/"
unsquashfs="$tree/staging_dir/host/bin/unsquashfs4"
"$tree/staging_dir/host/bin/fwtool" -i "$output/sysupgrade-metadata.json" "$image"
python3 - "$output/sysupgrade-metadata.json" <<'PY'
import json
import sys
from pathlib import Path
metadata = json.loads(Path(sys.argv[1]).read_text())
if "yunxm,mp716" not in metadata["supported_devices"]:
    raise SystemExit("Fast image is missing MP716 sysupgrade metadata")
PY
python3 scripts/verify-joint-image.py "$image" "$unsquashfs" --web-report build/web-release-check.json \
  --staged-root "$overlay" --report "$output/joint-image.json"
offset=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["squashfs_offset"])' "$output/joint-image.json")
"$unsquashfs" -offset "$offset" -ls "$image" > "$output/rootfs-files.txt"
source scripts/check-native-rootfs.sh
check_native_rootfs "$output/rootfs-files.txt" 'squashfs-root/'
"$unsquashfs" -offset "$offset" -ll "$image" > "$output/native-rootfs-modes.txt"
check_native_rootfs_access "$output/native-rootfs-modes.txt" 'squashfs-root/'
python3 scripts/check-native-vpn-plugin.py --openvpn-wireguard --openwrt-tree "$tree" --output "$output" --image-type sysupgrade \
  --report "$output/vpn-plugin-abi-report.json"
python3 scripts/check-native-vpn-crypto.py --openvpn-wireguard "$config" "$output/rootfs-files.txt" --report "$output/vpn-crypto-report.json"
bash scripts/check-target-ucode.sh sysupgrade "$unsquashfs" "$image" "$offset" \
  2>&1 | tee "$output/ucode-compile.log"
(cd "$output" && sha256sum "${image##*/}" > SHA256SUMS)
python3 scripts/record-test-build.py "$output" "$(cat config/openwrt.commit)" imagebuilder
# This quick-mode package has the same complete payload and a disposable lab
# signature. Only the full two-image workflow can produce a production package.
package="$output/MP716-$version-imagebuilder-test.mp716upd"
python3 packer/mp716_fwpack.py pack --payload "$image" --private-key "$work/keys/ci-test.priv" \
  --out "$package" --hardware-revision ci-lab --firmware-version "$version" --web-ui "$web_version" \
  --build-time "$(date -u -d "@${SOURCE_DATE_EPOCH:-$(git show -s --format=%ct HEAD)}" +%Y-%m-%dT%H:%M:%SZ)"
cp "$work/keys/upgrade.pub" "$output/test-upgrade.pub"
python3 packer/mp716_fwverify.py "$package" --public-key "$output/test-upgrade.pub" \
  --profile config/test-device.profile | tee "$output/offline-verify.json"
python3 scripts/check-production-image-budget.py "$package"
(cd "$output" && sha256sum "${package##*/}" test-upgrade.pub >> SHA256SUMS)
