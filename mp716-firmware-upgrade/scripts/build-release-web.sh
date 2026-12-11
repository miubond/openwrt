#!/bin/bash
# Build the canonical, committed Vue snapshot in native device mode.
set -euo pipefail
mkdir -p build/ci-logs
python3 scripts/sync-web-reference.py 2>&1 | tee build/ci-logs/web-source.log
python3 scripts/check-web-release.py
{
	npm ci --prefix web --ignore-scripts --include=optional --no-audit --no-fund
	# The lockfile supplies the platform binary. Load it before starting the
	# tests so an unavailable optional package fails with a concrete error.
	(cd web && node -e 'require("@parcel/watcher"); console.log("Locked @parcel/watcher native binding loaded")')
} 2>&1 | tee build/ci-logs/npm-ci.log
python3 scripts/firmware_web_profile.py --dist web/dist-openwrt "$@" 2>&1 | tee build/ci-logs/vue-build.log
python3 scripts/check-web-release.py --dist web/dist-openwrt --report build/web-release-check.json
