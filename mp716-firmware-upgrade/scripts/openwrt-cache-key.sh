#!/bin/bash
# Host tools embed absolute paths. Use the same key for lookup, restore and save.
set -euo pipefail
project=$(cd "$(dirname "$0")/.." && pwd -P)
base=${MP716_OPENWRT_CACHE_DIR:-"$HOME/.cache/mp716-firmware"}
{
	printf '%s\n' mp716-toolchain-v3 "$(realpath -m "$base")"
	cat "$project/config/openwrt.commit" "$project/config/openwrt-packages.commit" \
		"$project/config/openwrt-toolchain.conf"
	uname -sm
	cat /etc/os-release
	getconf GNU_LIBC_VERSION
	LC_ALL=C cc --version
	LC_ALL=C ld --version
	LC_ALL=C make --version
	sha256sum < "$project/openwrt-overlay/tools/squashfs4/patches/910-mp716-xz-contexts.patch"
} | sha256sum | cut -d ' ' -f1
