#!/bin/bash
# Fast LAN via pinned Image Builder; RAM via cached incremental OpenWrt build.
set -euo pipefail
project=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$project"
inputs=$(realpath -e "${1:?Image Builder artifact directory}")
expected=${2:?Image Builder manifest SHA256 required}
export MP716_CCACHE_DIR="${MP716_CCACHE_DIR:-$HOME/.cache/mp716-compiler-results}"
export MP716_DOWNLOAD_DIR="${MP716_DOWNLOAD_DIR:-$HOME/.cache/mp716-openwrt-downloads}"
export MP716_REQUIRE_UCODE_COMPILE=1
export MP716_BUILD_MODE="${MP716_BUILD_MODE:-fast-firmware}"
export MP716_KEEP_BASELINE=1
export CCACHE_COMPILERCHECK=content
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-1Gi}"
MP716_HOSTPKG_SESSION=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
export MP716_HOSTPKG_SESSION
rm -rf -- build/target-images build/ram-images build/ci-logs
rm -f -- build/payload.bin build/web-release-check.json
mkdir -p build/target-images build/ram-images build/ci-logs
started=$SECONDS
finish() {
	local status=$?
	python3 scripts/emit-ci-build-reports.py --status "$status" --wall-seconds "$((SECONDS - started))" \
		--route fast-imagebuilder || { [ "$status" -ne 0 ] || status=2; }
	if [ "$status" -ne 0 ]; then
		rm -f -- build/ci-release/ci-test.priv
	fi
	exit "$status"
}
trap finish EXIT
FIRMWARE_VERSION=$(cat config/firmware.version)
WEB_VERSION=$(python3 scripts/firmware_web_profile.py --version)
sed -e "s/^installed_custom_firmware=.*/installed_custom_firmware=$FIRMWARE_VERSION/" \
	-e "s/^web_ui=.*/web_ui=$WEB_VERSION/" config/test-device.profile > build/target-device.profile
sed "s/^web_ui=.*/web_ui=$WEB_VERSION/" config/test-device.profile > build/ram-device.profile
TIMEFORMAT='MP716 Web build elapsed: %3R s'
{ time bash scripts/build-release-web.sh; } 2>&1 | tee build/ci-logs/web.log
export MP716_WEB_RELEASE_REPORT="$PWD/build/web-release-check.json"
python3 scripts/prepare-ci-test-key.py
export MP716_TEST_PUBLIC_KEY="$PWD/build/ci-release/upgrade.pub"
TIMEFORMAT='LAN imagebuilder elapsed: %3R s'
{ time bash scripts/build-imagebuilder.sh "$inputs" "$expected" build/target-images; } \
	2>&1 | tee build/ci-logs/sysupgrade.log
grep -E '^(LAN imagebuilder|MP716 (toolchain cache|build plan))' build/ci-logs/sysupgrade.log \
	> build/target-images/build-timing.txt || true
(cd build/target-images && sha256sum -c SHA256SUMS)
python3 scripts/check-native-vpn-crypto.py --openvpn-wireguard build/target-images/openwrt.config \
	build/target-images/rootfs-files.txt --report build/target-images/vpn-crypto-report.json \
	2>&1 | tee build/ci-logs/sysupgrade-vpn-crypto.log
set -- build/target-images/*-yunxm_mp716-squashfs-sysupgrade.bin
test "$#" -eq 1
cp "$1" build/payload.bin
if [ "${MP716_FAST_SKIP_RAM:-0}" = 1 ]; then
	echo 'RAM initramfs skipped: standalone Image Builder LAN upgrade path' | tee build/ci-logs/initramfs.log
	mkdir -p build/ram-images
	printf '{"skipped":true,"reason":"lan_only_fast_path","hardware_acceptance":"UNVERIFIED"}\n' \
		> build/ram-images/fast-path-skip.json
else
	TIMEFORMAT='RAM initramfs elapsed: %3R s'
	{ time bash scripts/build-openwrt-cached.sh --ram-web web/dist-openwrt \
		build/ram-device.profile build/ram-images; } 2>&1 | tee build/ci-logs/initramfs.log
	grep -E '^(MP716 (toolchain cache|build plan)|RAM initramfs elapsed:)' build/ci-logs/initramfs.log \
		> build/ram-images/build-timing.txt || true
	(cd build/ram-images && sha256sum -c SHA256SUMS)
	python3 scripts/check-native-vpn-crypto.py --openvpn-wireguard build/ram-images/openwrt.config \
		build/ram-images/initramfs-files.txt --report build/ram-images/vpn-crypto-report.json \
		2>&1 | tee build/ci-logs/initramfs-vpn-crypto.log
fi
mkdir -p build/ci-test-artifacts
TIMEFORMAT='Test container elapsed: %3R s'
{ time bash scripts/package-ci-test.sh "$PWD/build/ci-test-artifacts"; } 2>&1 | tee build/ci-logs/package-ci-test.log