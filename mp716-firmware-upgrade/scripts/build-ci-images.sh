#!/bin/bash
# Build and validate both MP716 images on the same CI runner.
set -euo pipefail
export MP716_BUILD_ROUTE="${MP716_BUILD_ROUTE:-full-openwrt}"
export MP716_CCACHE_DIR="${MP716_CCACHE_DIR:-$HOME/.cache/mp716-compiler-results}"
export MP716_DOWNLOAD_DIR="${MP716_DOWNLOAD_DIR:-$HOME/.cache/mp716-openwrt-downloads}"
export MP716_REQUIRE_UCODE_COMPILE=1
export CCACHE_COMPILERCHECK=content
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-1Gi}"
# BEGIN HOSTPKG BUILD SESSION
# Always replace an inherited value: only this invocation's LAN/RAM pair may
# share host packages, including on persistent self-hosted runners.
MP716_HOSTPKG_SESSION=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
export MP716_HOSTPKG_SESSION
# END HOSTPKG BUILD SESSION
case "${MP716_BUILD_MODE:-auto}" in
incremental|fast-firmware|auto)
	export MP716_KEEP_BASELINE=1
	;;
esac
# All results below must belong to this run, including when a build fails.
rm -rf -- build/target-images build/ram-images build/ci-logs
rm -f -- build/payload.bin build/web-release-check.json
mkdir -p build/target-images build/ram-images build/ci-logs
started=$SECONDS
finish() {
    local status=$?
    python3 scripts/emit-ci-build-reports.py --status "$status" --wall-seconds "$((SECONDS - started))" || {
        [ "$status" -ne 0 ] || status=2
    }
    if [ "$status" -ne 0 ] && [ -z "${MP716_PRODUCTION_PUBLIC_KEY:-}" ]; then
        rm -f -- build/ci-release/ci-test.priv
    fi
    exit "$status"
}
trap finish EXIT
FIRMWARE_VERSION=$(cat config/firmware.version)
WEB_VERSION=$(python3 scripts/firmware_web_profile.py --version)
profile=config/test-device.profile
if [ -n "${MP716_PRODUCTION_PUBLIC_KEY:-}" ]; then
  profile=config/production-device.profile
fi
sed -e "s/^installed_custom_firmware=.*/installed_custom_firmware=$FIRMWARE_VERSION/" \
  -e "s/^web_ui=.*/web_ui=$WEB_VERSION/" "$profile" > build/target-device.profile
sed "s/^web_ui=.*/web_ui=$WEB_VERSION/" "$profile" > build/ram-device.profile
TIMEFORMAT='MP716 Web build elapsed: %3R s'
{ time bash scripts/build-release-web.sh; } 2>&1 | tee build/ci-logs/web.log
export MP716_WEB_RELEASE_REPORT="$PWD/build/web-release-check.json"
if [ -z "${MP716_PRODUCTION_PUBLIC_KEY:-}" ]; then
  python3 scripts/prepare-ci-test-key.py
  export MP716_TEST_PUBLIC_KEY="$PWD/build/ci-release/upgrade.pub"
fi
TIMEFORMAT='LAN sysupgrade elapsed: %3R s'
{ time bash scripts/build-openwrt-cached.sh --lan-candidate web/dist-openwrt \
  build/target-device.profile build/target-images; } 2>&1 | tee build/ci-logs/sysupgrade.log
grep -E '^(MP716 (toolchain cache|build plan)|LAN sysupgrade elapsed:)' build/ci-logs/sysupgrade.log > build/target-images/build-timing.txt || true
(cd build/target-images && sha256sum -c SHA256SUMS)
python3 scripts/check-native-vpn-crypto.py --openvpn-wireguard build/target-images/openwrt.config \
  build/target-images/rootfs-files.txt --report build/target-images/vpn-crypto-report.json \
  2>&1 | tee build/ci-logs/sysupgrade-vpn-crypto.log
TIMEFORMAT='RAM initramfs elapsed: %3R s'
{ time bash scripts/build-openwrt-cached.sh --ram-web web/dist-openwrt \
  build/ram-device.profile build/ram-images; } 2>&1 | tee build/ci-logs/initramfs.log
grep -E '^(MP716 (toolchain cache|build plan)|RAM initramfs elapsed:)' build/ci-logs/initramfs.log > build/ram-images/build-timing.txt || true
(cd build/ram-images && sha256sum -c SHA256SUMS)
python3 scripts/check-native-vpn-crypto.py --openvpn-wireguard build/ram-images/openwrt.config \
  build/ram-images/initramfs-files.txt --report build/ram-images/vpn-crypto-report.json \
  2>&1 | tee build/ci-logs/initramfs-vpn-crypto.log
set -- build/target-images/*-yunxm_mp716-squashfs-sysupgrade.bin
test "$#" -eq 1
cp "$1" build/payload.bin
