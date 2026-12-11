#!/bin/bash
# Use one stable OpenWrt checkout per host/ABI. Only CI owns the cache directory.
set -euo pipefail

if [ "$#" -ne 4 ]; then
	echo "usage: bash $0 --ram-web|--lan-candidate WEB_INPUT DEVICE_PROFILE OUTPUT_DIR" >&2
	exit 2
fi
case "$1" in
	--ram-web|--lan-candidate) ;;
	*) echo "Unsupported cached build mode: $1" >&2; exit 2 ;;
esac

project=$(cd "$(dirname "$0")/.." && pwd -P)
pin=$(cat "$project/config/openwrt.commit")
[[ "$pin" =~ ^[0-9a-f]{40}$ ]] || { echo "Invalid OpenWrt commit." >&2; exit 2; }

key=$(bash "$project/scripts/openwrt-cache-key.sh")
base=${MP716_OPENWRT_CACHE_DIR:-"$HOME/.cache/mp716-firmware"}
umask 077
mkdir -p "$base"
base=$(cd "$base" && pwd -P)
cache="$base/$key"
mkdir -p "$cache"
if [ ! -O "$base" ] || [ ! -O "$cache" ] || [ -L "$cache" ]; then
	echo "OpenWrt cache directories must be owned by the runner." >&2
	exit 2
fi

# Both workflows can run on one runner. Keep the lock until image inspection
# finishes, so the second build cannot change the first build's files.
exec 9>"$cache/build.lock"
echo "Waiting for MP716 toolchain cache $key"
flock 9
tree="$cache/openwrt"
if [ -L "$tree" ] || { [ -e "$tree" ] && [ ! -O "$tree" ]; }; then
	echo "OpenWrt cache checkout must be owned by the runner and cannot be a symlink." >&2
	exit 2
fi
# BEGIN VERIFIED TOOLCHAIN CACHE
# Image/rootfs validation can fail after the toolchain is complete. Qualify
# only host tools and the cross toolchain, independently of target images.
# This EXIT handler still owns fd 9's flock and never changes the build status.
verify_toolchain_cache() {
	local probe compiler host_tool gcc_version binutils_version
	local compilers=("$tree"/staging_dir/toolchain-mipsel_*/bin/*-openwrt-linux-musl-gcc)
	[ "${#compilers[@]}" -eq 1 ] && [ -x "${compilers[0]}" ] || return 1
	command -v timeout >/dev/null && command -v readelf >/dev/null || return 1
	compiler=${compilers[0]}
	gcc_version=$(sed -n 's/^gcc=//p' "$project/config/openwrt-toolchain.conf")
	binutils_version=$(sed -n 's/^binutils=//p' "$project/config/openwrt-toolchain.conf")
	[ "$(timeout 10s "$compiler" -dumpfullversion)" = "$gcc_version" ] || return 1
	[ "$(timeout 10s "$compiler" -dumpmachine)" = mipsel-openwrt-linux-musl ] || return 1
	timeout 10s "${compiler%-gcc}-ld" --version | sed -n '1p' | grep -Fq " $binutils_version" || return 1
	for host_tool in unsquashfs4 fwtool cpio ccache; do
		[ -x "$tree/staging_dir/host/bin/$host_tool" ] || return 1
	done
	probe=$(mktemp -d "$cache/toolchain-probe.XXXXXX") || return 1
	cat > "$probe/check.c" <<'C'
#include <stdint.h>
#include <stdio.h>
int main(void) { uint32_t value = 716u; return printf("%u\n", (unsigned)value) < 0; }
C
	# Link against the cross libc/startup files; never run the target program.
	if timeout -s KILL 30s "$compiler" -std=c99 -Werror "$probe/check.c" -o "$probe/check.elf" &&
		LC_ALL=C readelf -h "$probe/check.elf" > "$probe/header" &&
		grep -Eq 'Class:[[:space:]]+ELF32' "$probe/header" &&
		grep -Eq 'Data:.*little endian' "$probe/header" &&
		grep -Eq 'Machine:.*MIPS' "$probe/header" &&
		grep -Eq 'Flags:.*mips32r2' "$probe/header" &&
		grep -Eq 'Type:[[:space:]]+(EXEC|DYN)' "$probe/header"; then
		printf 'schema=2\ncache_key=%s\nformat=ELF32-LSB-MIPS\n' "$key" > "$cache/toolchain-verified.new" &&
			mv -f -- "$cache/toolchain-verified.new" "$cache/toolchain-verified"
	else
		rm -f -- "$cache/toolchain-verified" "$cache/toolchain-verified.new"
	fi
	rm -rf -- "$probe"
	[ -f "$cache/toolchain-verified" ]
}
finish_toolchain_cache() {
	local status=$1
	trap - EXIT
	set +e
	# An older marker must not authorize saving a newly broken toolchain.
	rm -f -- "$cache/toolchain-verified" "$cache/toolchain-verified.new"
	if verify_toolchain_cache; then
		echo "MP716 toolchain cache verified: $key (ELF32 LSB MIPS; image status $status)"
	else
		echo "MP716 toolchain cache not verified: $key (image status $status); cache save disabled" >&2
	fi
	exit "$status"
}
shopt -s nullglob
trap 'finish_toolchain_cache "$?"' EXIT
if [ -n "${GITHUB_OUTPUT:-}" ]; then
	printf 'toolchain-cache-marker=%s\n' "$cache/toolchain-verified" >> "$GITHUB_OUTPUT"
fi
# END VERIFIED TOOLCHAIN CACHE
reason=missing_marker
if [ -f "$cache/toolchain-verified" ] && [ ! -L "$cache/toolchain-verified" ]; then
	reason=marker_mismatch
	if grep -Fxq 'schema=2' "$cache/toolchain-verified" &&
		grep -Fxq "cache_key=$key" "$cache/toolchain-verified"; then
		reason=compiler_or_host_probe_failed
		if verify_toolchain_cache; then
			reason=validated
		fi
	fi
fi
if [ "$reason" = validated ]; then
	toolchain_bytes=$(du -sb -- "$tree"/{build_dir,staging_dir}/{host,toolchain-*} | awk '{ total += $1 } END { print total+0 }')
	echo "MP716 toolchain cache hit: $key reason=$reason bytes=$toolchain_bytes"
else
	echo "MP716 toolchain cache cold or incomplete: $key reason=$reason bytes=0"
	# Discard metadata and compiled state together. An incomplete archive must
	# never leave build stamps that make OpenWrt skip a required rebuild.
	rm -rf -- "$tree" "$cache/toolchain-verified" "$cache/hostpkg-session"
fi

umask 022
if [ ! -d "$tree/.git" ]; then
	git init -q "$tree"
fi
if ! git -C "$tree" cat-file -e "$pin^{commit}" 2>/dev/null; then
	git -C "$tree" fetch --depth 1 https://github.com/openwrt/openwrt.git "$pin"
fi
if [ "$(git -C "$tree" rev-parse HEAD 2>/dev/null || true)" != "$pin" ]; then
	git -C "$tree" checkout --detach "$pin"
	# Restored stamps are older than a fresh checkout. Normalize tracked
	# host/toolchain inputs only after Git verifies their exact contents.
	git -C "$tree" diff --quiet HEAD -- include tools toolchain rules.mk
	source_epoch=$(git -C "$tree" show -s --format=%ct "$pin")
	(
		cd "$tree"
		git ls-files -z -- include tools toolchain rules.mk |
			xargs -0r touch -h -d "@$source_epoch" --
	)
fi

requested_mode=${MP716_BUILD_MODE:-auto}
unset MP716_BASELINE_PROFILE MP716_BASELINE_CONFIG_SHA256
case "$requested_mode" in
	auto|fast-firmware|incremental|full-build) ;;
	*) echo "Unsupported firmware build mode: $requested_mode" >&2; exit 2 ;;
esac
if [ "${MP716_KEEP_BASELINE:-0}" = 1 ]; then
	profile=lan
	if [ "$1" = --ram-web ]; then profile=ram; fi
	export MP716_BASELINE_PROFILE="$profile"
	baseline="$cache/baseline-$profile"
	config_marker="$baseline.config"
	current=$(python3 "$project/scripts/openwrt-baseline.py" "$3" "${MP716_EXPORT_IMAGEBUILDER:-0}")
	previous=
	resolved_config=
	if [ -f "$config_marker" ] && [ ! -L "$config_marker" ]; then
		resolved_config=$(cat "$config_marker")
	fi
	if [ -f "$baseline" ] && [ ! -L "$baseline" ] && [[ "$resolved_config" =~ ^[a-f0-9]{64}$ ]]; then
		previous=$(cat "$baseline")
	fi
	mode=full-build
	baseline_reason=verified_baseline_missing
	if [ "$requested_mode" = full-build ]; then
		baseline_reason=full_build_requested
	elif [ -n "$previous" ] && [ "${previous%%$'\n'*}" != "${current%%$'\n'*}" ]; then
		baseline_reason=compiled_dependencies_changed
	elif [ -n "$previous" ] && [ -d "$tree/bin-$profile/targets/ramips/mt76x8" ] &&
		[ -d "$tree/build_dir/target-mipsel_24kc_musl_$profile" ] &&
		[ -d "$tree/staging_dir/target-mipsel_24kc_musl_$profile" ]; then
		mode=incremental
		baseline_reason=mp716_package_or_device_profile_changed
		if [ "$previous" = "$current" ]; then
			mode=fast-firmware
			baseline_reason=compiled_inputs_match
		fi
	fi
	if [ "$requested_mode" = fast-firmware ] && [ "$mode" != fast-firmware ]; then
		echo "MP716 build plan: requested=$requested_mode effective=rejected reason=$baseline_reason"
		echo "MP716 baseline rejected: $profile reason=$baseline_reason" >&2
		exit 2
	fi
	rm -f -- "$baseline"
	if [ "$mode" = full-build ]; then
		rm -rf -- "$tree/build_dir"/target-*_"$profile" "$tree/staging_dir"/target-*_"$profile" "$tree/bin-$profile"
	else
		export MP716_BASELINE_CONFIG_SHA256="$resolved_config"
		# Reinstall into a fresh rootfs and relink the RAM payload even when
		# all packages and kernel objects can be reused.
		rm -f -- "$tree/staging_dir"/target-*_"$profile"/stamp/{.package_install,.target_install}
	fi
	# Delete image files so validation cannot pick up the previous rootfs.
	rm -f -- "$tree/bin-$profile/targets/ramips/mt76x8/"*-yunxm_mp716-*.bin
else
	[ "$requested_mode" != fast-firmware ] || { echo "fast-firmware requires a verified LAN and RAM baseline." >&2; exit 2; }
	mode=full-build
	baseline_reason=disabled
fi
echo "MP716 build plan: requested=$requested_mode effective=$mode reason=$baseline_reason"
export MP716_EFFECTIVE_MODE="$mode"

if [ "${MP716_KEEP_BASELINE:-0}" != 1 ] && [ -f "$tree/.config" ]; then
	# OpenWrt's clean keeps build_dir/host, build_dir/toolchain-*,
	# staging_dir/host and staging_dir/toolchain-*.
	make -C "$tree" clean
	rm -f -- "$cache/baseline-lan" "$cache/baseline-ram"
fi
# BEGIN HOSTPKG SESSION GUARD
# This code still owns fd 9's flock. hostpkg is deliberately excluded from the
# remote cache; persistent local checkouts must also reject another CI session.
hostpkg_marker="$cache/hostpkg-session"
hostpkg_session=${MP716_HOSTPKG_SESSION:-}
hostpkg_valid=0
hostpkg_keep=0
if [[ "$hostpkg_session" =~ ^[0-9a-f]{32}$ ]]; then
	hostpkg_valid=1
	if [ ! -L "$hostpkg_marker" ] && [ -f "$hostpkg_marker" ] &&
		[ "$(cat -- "$hostpkg_marker")" = "$hostpkg_session" ]; then
		hostpkg_keep=1
	fi
fi
if [ "$hostpkg_keep" -ne 1 ]; then
	rm -rf -- "$tree/build_dir/hostpkg" "$tree/staging_dir/hostpkg"
	rm -f -- "$hostpkg_marker"
fi
if [ "$hostpkg_valid" -eq 1 ]; then
	(umask 077; printf '%s\n' "$hostpkg_session" > "$hostpkg_marker")
fi
# END HOSTPKG SESSION GUARD
# Recreate the overlay on every build, including the key.
rm -rf -- "$tree/files"
if [ "${MP716_KEEP_BASELINE:-0}" != 1 ]; then
	rm -rf -- "$tree/bin/targets/ramips/mt76x8"
fi
git -C "$tree" restore -- target/linux/ramips/image/mt76x8.mk

bash "$project/scripts/build-openwrt-test.sh" "$1" "$2" "$tree" "$3" "$4"
# Inspect the delivered image's ELF while fd 9 still protects this build/tree.
# This wrapper is outside the toolchain key; ABI checks cannot invalidate it.
case "$1" in
	--ram-web) plugin_image_type=initramfs ;;
	--lan-candidate) plugin_image_type=sysupgrade ;;
esac
python3 "$project/scripts/check-native-vpn-plugin.py" --openvpn-wireguard --openwrt-tree "$tree" \
	--output "$4" --image-type "$plugin_image_type" --report "$4/vpn-plugin-abi-report.json"
if [ "${MP716_KEEP_BASELINE:-0}" = 1 ]; then
	sha256sum < "$4/openwrt.config" | cut -d ' ' -f1 > "$config_marker.new"
	mv -f -- "$config_marker.new" "$config_marker"
	printf '%s\n' "$current" > "$baseline.new"
	mv -f -- "$baseline.new" "$baseline"
fi
