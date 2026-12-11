#!/bin/bash
# Audit Actions restore vs on-disk toolchain state (no OpenWrt build).
set -euo pipefail
project=$(cd "$(dirname "$0")/.." && pwd -P)
key=$(bash "$project/scripts/openwrt-cache-key.sh")
base=${MP716_OPENWRT_CACHE_DIR:-"$HOME/.cache/mp716-firmware"}
base=$(realpath -m "$base")
cache="$base/$key"
tree="$cache/openwrt"
marker="$cache/toolchain-verified"
json=0
actions_hit=
actions_key=
while [ "$#" -gt 0 ]; do
	case "$1" in
	--json) json=1 ;;
	--actions-hit) actions_hit=$2; shift ;;
	--actions-key) actions_key=$2; shift ;;
	*) echo "usage: $0 [--json] [--actions-hit true|false] [--actions-key KEY]" >&2; exit 2 ;;
	esac
	shift
done

bytes=0
if [ -d "$cache/openwrt" ]; then
	bytes=$(du -sb -- "$cache"/{toolchain-verified,openwrt/build_dir,openwrt/staging_dir} 2>/dev/null |
		awk '{ total += $1 } END { print total+0 }' || echo 0)
fi

verified=0
reason=missing_tree
if [ -d "$tree" ]; then
	reason=missing_marker
	if [ -f "$marker" ] && [ ! -L "$marker" ]; then
		reason=marker_mismatch
		if grep -Fxq 'schema=2' "$marker" && grep -Fxq "cache_key=$key" "$marker"; then
			reason=probe_failed
			# Reuse the verified probe from the cached wrapper.
			extract=$(
				sed -n '/^verify_toolchain_cache()/,/^}$/p' "$project/scripts/build-openwrt-cached.sh"
			)
			if env cache="$cache" tree="$tree" key="$key" project="$project" bash -c '
				set -euo pipefail
				shopt -s nullglob
				'"$extract"'
				verify_toolchain_cache
			'; then
				verified=1
				reason=validated
			fi
		fi
	fi
fi

mismatch=
if [ -n "$actions_hit" ]; then
	if [ "$actions_hit" = true ] && [ "$verified" -ne 1 ]; then
		mismatch=actions_reported_hit_but_local_probe_failed
	elif [ "$actions_hit" = false ] && [ "$verified" -eq 1 ]; then
		mismatch=actions_reported_miss_but_local_probe_passed
	fi
fi

report="cache_key=$key on_disk_bytes=$bytes verified=$verified reason=$reason"
[ -n "$mismatch" ] && report="$report mismatch=$mismatch"
[ -n "$actions_key" ] && report="$report actions_key=$actions_key"

if [ "$json" -eq 1 ]; then
	actions_json=null
	if [ "$actions_hit" = true ]; then actions_json=true; elif [ "$actions_hit" = false ]; then actions_json=false; fi
	printf '{"cache_key":"%s","on_disk_bytes":%s,"verified":%s,"reason":"%s","mismatch":"%s","actions_hit":%s}\n' \
		"$key" "$bytes" "$verified" "$reason" "${mismatch:-}" "$actions_json"
else
	echo "$report"
fi

if [ -n "$mismatch" ]; then
	echo "::warning::$mismatch ($report)"
fi