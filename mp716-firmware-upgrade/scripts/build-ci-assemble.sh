#!/bin/bash
# Finalize a CI image pair: payload.bin and build reports (no OpenWrt compile).
set -euo pipefail
export MP716_BUILD_ROUTE="${MP716_BUILD_ROUTE:-full-openwrt}"
started=${MP716_CI_ASSEMBLE_STARTED:-$SECONDS}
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

if [ ! -f build/ram-images/fast-path-skip.json ]; then
	set -- build/ram-images/*-initramfs-ram-web-kernel.bin
	test "$#" -eq 1
fi
set -- build/target-images/*-yunxm_mp716-squashfs-sysupgrade.bin
test "$#" -eq 1
cp "$1" build/payload.bin