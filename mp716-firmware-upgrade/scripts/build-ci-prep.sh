#!/bin/bash
# Shared MP716 CI preamble: Web build, device profiles, and optional CI test key.
set -euo pipefail
export MP716_BUILD_ROUTE="${MP716_BUILD_ROUTE:-full-openwrt}"
export MP716_CCACHE_DIR="${MP716_CCACHE_DIR:-$HOME/.cache/mp716-compiler-results}"
export MP716_DOWNLOAD_DIR="${MP716_DOWNLOAD_DIR:-$HOME/.cache/mp716-openwrt-downloads}"
export MP716_REQUIRE_UCODE_COMPILE=1
export CCACHE_COMPILERCHECK=content
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-1Gi}"
# BEGIN HOSTPKG BUILD SESSION
MP716_HOSTPKG_SESSION=$(python3 -c 'import secrets; print(secrets.token_hex(16))')
export MP716_HOSTPKG_SESSION
# END HOSTPKG BUILD SESSION

case "${MP716_BUILD_MODE:-auto}" in
incremental|fast-firmware|auto)
	export MP716_KEEP_BASELINE=1
	;;
esac

FIRMWARE_VERSION=$(cat config/firmware.version)
WEB_VERSION=$(python3 scripts/firmware_web_profile.py --version)
profile=config/test-device.profile
if [ -n "${MP716_PRODUCTION_PUBLIC_KEY:-}" ]; then
	profile=config/production-device.profile
fi
mkdir -p build/ci-logs build/target-images build/ram-images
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
