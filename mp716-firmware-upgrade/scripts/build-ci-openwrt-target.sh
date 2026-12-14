#!/bin/bash
# Build and validate one OpenWrt profile (lan or ram) after build-ci-prep.sh.
set -euo pipefail
target=${1:?usage: build-ci-openwrt-target.sh lan|ram}
case "$target" in
lan|ram) ;;
*) echo "target must be lan or ram" >&2; exit 2 ;;
esac
export MP716_BUILD_ROUTE="${MP716_BUILD_ROUTE:-full-openwrt}"
export MP716_REQUIRE_UCODE_COMPILE=1
[ -d web/dist-openwrt ] || { echo "Missing web/dist-openwrt; run build-ci-prep.sh first" >&2; exit 2; }
[ -f build/target-device.profile ] || { echo "Missing build/target-device.profile" >&2; exit 2; }

mkdir -p build/ci-logs "build/$([ "$target" = lan ] && echo target-images || echo ram-images)"

if [ "$target" = lan ]; then
	TIMEFORMAT='LAN sysupgrade elapsed: %3R s'
	{ time bash scripts/build-openwrt-cached.sh --lan-candidate web/dist-openwrt \
		build/target-device.profile build/target-images; } 2>&1 | tee build/ci-logs/sysupgrade.log
	grep -E '^(MP716 (toolchain cache|build plan)|LAN sysupgrade elapsed:)' build/ci-logs/sysupgrade.log \
		> build/target-images/build-timing.txt || true
	out=build/target-images
	log_label=sysupgrade-vpn-crypto
	list=rootfs-files.txt
else
	TIMEFORMAT='RAM initramfs elapsed: %3R s'
	{ time bash scripts/build-openwrt-cached.sh --ram-web web/dist-openwrt \
		build/ram-device.profile build/ram-images; } 2>&1 | tee build/ci-logs/initramfs.log
	grep -E '^(MP716 (toolchain cache|build plan)|RAM initramfs elapsed:)' build/ci-logs/initramfs.log \
		> build/ram-images/build-timing.txt || true
	out=build/ram-images
	log_label=initramfs-vpn-crypto
	list=initramfs-files.txt
fi
(cd "$out" && sha256sum -c SHA256SUMS)
python3 scripts/check-native-vpn-crypto.py --openvpn-wireguard "$out/openwrt.config" \
	"$out/$list" --report "$out/vpn-crypto-report.json" \
	2>&1 | tee "build/ci-logs/$log_label.log"