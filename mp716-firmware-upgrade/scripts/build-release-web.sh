#!/bin/bash
# Build the canonical, committed Vue snapshot in native device mode.
set -euo pipefail
mkdir -p build/ci-logs
python3 scripts/sync-web-reference.py 2>&1 | tee build/ci-logs/web-source.log
python3 scripts/check-web-release.py
npm ci --prefix web --no-audit --no-fund 2>&1 | tee build/ci-logs/npm-ci.log
npm test --prefix web 2>&1 | tee build/ci-logs/vue-tests.log
npm run --prefix web build:openwrt 2>&1 | tee build/ci-logs/vue-build.log
python3 scripts/check-web-release.py --dist web/dist-openwrt --report build/web-release-check.json
