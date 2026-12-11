#!/bin/bash
# Use auto to resolve a mode from the verified baseline and current inputs.
set -euo pipefail
mode=${1:-auto}
if [ "$#" -gt 0 ]; then shift; fi
project=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$project"
export MP716_BUILD_MODE="$mode"

usage() {
	echo "usage: bash scripts/mp716-build-mode.sh <auto|web-only|fast-firmware|incremental|full-build> [web-only args...]" >&2
	exit 2
}

case "$mode" in
web-only)
	exec bash scripts/build-release-web.sh "$@"
	;;
auto|fast-firmware|incremental|full-build)
	[ "$#" -eq 0 ] || usage
	;;
*) usage ;;
esac

scratch=
if [ "$mode" = full-build ]; then
	# Isolate a cold run without deleting any reusable cache. Keep its caches
	# when an explicit cache root is supplied for a follow-up benchmark.
	if [ -z "${MP716_OPENWRT_CACHE_DIR:-}" ]; then
		scratch=$(mktemp -d "${TMPDIR:-/tmp}/mp716-cold.XXXXXX")
		trap 'rm -rf -- "$scratch"' EXIT
		export MP716_OPENWRT_CACHE_DIR="$scratch"
	fi
	export MP716_CCACHE_DIR="${MP716_CCACHE_DIR:-$MP716_OPENWRT_CACHE_DIR/ccache}"
	export MP716_DOWNLOAD_DIR="${MP716_DOWNLOAD_DIR:-$MP716_OPENWRT_CACHE_DIR/downloads}"
fi
if [ "$mode" = fast-firmware ] || [ "$mode" = incremental ]; then
	export MP716_KEEP_BASELINE=1
fi
if [ -n "$scratch" ]; then
	bash scripts/build-ci-images.sh
else
	exec bash scripts/build-ci-images.sh
fi
