#!/bin/bash
# Build and validate both MP716 images on the same CI runner.
set -euo pipefail
export MP716_BUILD_ROUTE="${MP716_BUILD_ROUTE:-full-openwrt}"
case "${MP716_BUILD_MODE:-auto}" in
incremental|fast-firmware|auto)
	export MP716_KEEP_BASELINE=1
	;;
esac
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

bash scripts/build-ci-prep.sh
skip_ram=0
if [ "${MP716_CI_SKIP_RAM:-0}" = 1 ] || [ "${MP716_FAST_SKIP_RAM:-0}" = 1 ]; then
	skip_ram=1
fi
case "${MP716_CI_TARGET:-both}" in
both)
	bash scripts/build-ci-openwrt-target.sh lan
	if [ "$skip_ram" -eq 1 ]; then
		printf '{"skipped":true,"reason":"lan_only_ci","hardware_acceptance":"UNVERIFIED"}\n' \
			> build/ram-images/fast-path-skip.json
	else
		bash scripts/build-ci-openwrt-target.sh ram
	fi
	;;
lan)
	bash scripts/build-ci-openwrt-target.sh lan
	printf '{"skipped":true,"reason":"lan_only_ci","hardware_acceptance":"UNVERIFIED"}\n' \
		> build/ram-images/fast-path-skip.json
	;;
ram)
	bash scripts/build-ci-openwrt-target.sh ram
	;;
*)
	echo "Unsupported MP716_CI_TARGET=${MP716_CI_TARGET}" >&2
	exit 2
	;;
esac
set -- build/target-images/*-yunxm_mp716-squashfs-sysupgrade.bin
test "$#" -eq 1
cp "$1" build/payload.bin