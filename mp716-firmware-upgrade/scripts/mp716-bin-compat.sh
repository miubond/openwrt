#!/bin/sh
# Run by mp716-bin-compat.py over strict host-key-checked SSH.
set -eu
umask 077
work=/tmp/mp716-bin-compat
jobs=/tmp/mp716-upgrade
cache=/tmp/mp716-ucb
policy=/etc/mp716-upgrade

fail() { printf '%s\n' "$*" >&2; exit 1; }
sha() { sha256sum "$1" | awk '{print $1}'; }
mounted() { awk -v target="$1" '$5 == target { found=1 } END { exit !found }' /proc/self/mountinfo; }
owned_mount() {
	awk -v source="${1#/tmp}" -v target="$2" \
		'$4 == source && $5 == target { found=1 } END { exit !found }' /proc/self/mountinfo
}

remove_mount() {
	if owned_mount "$1" "$2"; then umount "$2"; fi
}

bind_mount() {
	mount --bind "$1" "$2"
	if ! owned_mount "$1" "$2"; then
		if ! umount "$2"; then printf '%s\n' "$2" > "$work/.unverified-mount"; fi
		fail "Cannot verify the RAM mount: $2"
	fi
}

remove_runtime() {
	[ -e "$work" ] || return 0
	[ -d "$work" ] && [ ! -L "$work" ] && [ -f "$work/.owned" ] || return 1
	remove_mount "$work/bytecode" "$cache" || return 1
	remove_mount "$work/runtime/www/mp716/index.html" /www/index.html || return 1
	remove_mount "$work/runtime/www/mp716" /www/mp716 || return 1
	for target in /usr/share/mp716/httpd.uc /usr/share/mp716/firmware-job.uc \
		/usr/sbin/mp716-sysupgrade /usr/sbin/mp716-upgraded; do
		remove_mount "$work/runtime$target" "$target" || return 1
	done
	if [ -f "$work/.unverified-mount" ] && mounted "$(cat "$work/.unverified-mount")"; then
		return 1
	fi
	rm -rf -- "$work"
}

check_firmware_job() {
	[ ! -e "$jobs/LOCK" ] && [ ! -e /tmp/mp716-firmware-upload-apply.mp716upd ] ||
		fail 'A firmware apply operation is active'
	[ -e "$jobs/active-job.json" ] || return 0
	job=$(jsonfilter -i "$jobs/active-job.json" -e '@.job_id')
	case "$job" in ''|*[!0-9a-f]*) fail 'Unknown firmware job state' ;; esac
	[ "${#job}" -eq 16 ] || fail 'Invalid firmware job ID'
	phase=$(jsonfilter -i "$jobs/jobs/$job.json" -e '@.phase')
	case "$phase" in
		verified|failed|boot_confirmed) return 0 ;;
		submitted|applying)
			[ "$1" = remove ] || fail 'A firmware job is still active'
			for stage in /tmp/mp716-sysupgrade.*; do
				[ ! -d "$stage" ] || fail 'A firmware apply worker has staged an upgrade'
			done
			result="$jobs/apply-result.json"
			[ -f "$result" ] && [ "$(jsonfilter -i "$result" -t '@.error')" = string ] ||
				fail 'A firmware job is still active'
			apply_error=$(jsonfilter -i "$result" -e '@.error') || fail 'A firmware job is still active'
			case "$apply_error" in *[![:space:]]*) ;; *) fail 'A firmware job is still active' ;; esac
			;;
		*) fail 'A firmware job is still active' ;;
	esac
}

[ "$(id -u)" = 0 ] || fail 'Root SSH is required'
[ "$(cat /tmp/sysinfo/board_name)" = yunxm,mp716 ] || fail 'Not an MP716'
[ "$(cat /rom/etc/mp716-build.version)" = "$2" ] &&
	[ "$(cat /etc/mp716-build.version)" = "$2" ] || fail 'Expected the original 1.0.19 runtime'
awk '$4 == "/" && $5 == "/tmp" && / - tmpfs / { found=1 } END { exit !found }' /proc/self/mountinfo ||
	fail '/tmp is not the expected RAM filesystem'

mkdir -p "$jobs" "$cache"
exec 9>>"$jobs/jobs.lock"
flock -xn 9 || fail 'A firmware task holds the upgrade lock'
check_firmware_job "$1"

if [ "$1" = remove ]; then
	remove_runtime || fail 'A compatibility mount is busy; retry or reboot the router'
	printf '%s\n' 'MP716 RAM compatibility removed'
	exit 0
fi

[ "$1" = install ] && [ "$#" -eq 8 ] || fail 'Invalid compatibility action'
[ "$(sha /etc/openwrt_release)" = "$4" ] && [ "$(sha /usr/bin/ucode)" = "$5" ] &&
	[ "$(sha /lib/libc.so)" = "$6" ] && [ "$(sha /lib/libgcc_s.so.1)" = "$7" ] ||
	fail 'Installed OpenWrt or ucode ABI differs from the signed candidate'
[ "$(sha "$policy/upgrade.pub")" = "$8" ] && [ "$(cat "$policy/production-release.sha256")" = "$8" ] &&
	[ "$(cat "$policy/upgrade-policy")" = production ] || fail 'Installed production trust does not match'

available=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo)
tmp_free=$(df -k /tmp | awk 'NR == 2 {print $4}')
needed=$(($3 + 2048))
[ "$available" -ge "$needed" ] && [ "$tmp_free" -ge "$needed" ] || fail 'Insufficient RAM for compatibility files'

targets='/usr/sbin/mp716-upgraded /usr/sbin/mp716-sysupgrade /usr/share/mp716/firmware-job.uc /usr/share/mp716/httpd.uc /www/mp716 /www/index.html'
for target in $targets "$cache"; do
	[ -e "$target" ] && [ ! -L "$target" ] && ! mounted "$target" || fail "Unexpected runtime path: $target"
done

mkdir "$work" || fail 'Remove the previous compatibility runtime first'
: > "$work/.owned"
trap 'rc=$?; trap - EXIT; if [ "$rc" -ne 0 ]; then remove_runtime || echo "Rollback incomplete; reboot the router" >&2; fi; exit "$rc"' EXIT
trap 'exit 1' HUP INT TERM
mkdir "$work/runtime" "$work/bytecode"
tar -xf - -C "$work/runtime"
find "$work/runtime/www" -type d -exec chmod 755 {} \;

exec 8>>"$cache/httpd.lock"
flock -xn 8 || fail 'The management gateway is compiling'
for target in $targets; do
	source="$work/runtime$target"
	if [ "$target" = /www/index.html ]; then source="$work/runtime/www/mp716/index.html"; fi
	bind_mount "$source" "$target"
done
/usr/sbin/mp716-upgraded error-name 0 | grep -qF '"error":"ok"'
for name in httpd admin-tick firmware-verify-task; do
	/usr/bin/ucode -c -s -o "$work/bytecode/$name.ucb" "/usr/share/mp716/$name.uc"
done
bind_mount "$work/bytecode" "$cache"
REQUEST_METHOD=GET REQUEST_URI=/cgi-bin/mp716/auth/prelogin /www/cgi-bin/mp716 > "$work/smoke.json"
version=$(sed -n '/^{/,$p' "$work/smoke.json" | jsonfilter -e '@.data.firmwareVersion')
grep -q '^Status: 200 ' "$work/smoke.json" && [ "$version" = "$2" ] ||
	fail 'Management gateway smoke check failed'
rm -f "$work/smoke.json"
trap - EXIT HUP INT TERM
printf '%s\n' 'MP716 RAM compatibility installed'
