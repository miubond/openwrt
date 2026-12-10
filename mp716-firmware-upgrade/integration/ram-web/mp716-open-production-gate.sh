#!/bin/sh
# Activate the production policy using the completed hardware acceptance record.
set -e

fail() {
	echo "$*" >&2
	exit 1
}

[ "$#" -eq 2 ] && [ "$1" = '--acceptance-record' ] ||
	fail "Usage: $0 --acceptance-record FILE"
record=$2
[ -f "$record" ] && [ -r "$record" ] || fail 'Missing production acceptance record'

read_field() {
	awk -F= -v name="$1" '$1 == name { ++count; value = substr($0, length(name) + 2) }
		END { if (count != 1) exit 1; print value }' "$2"
}

dir=/etc/mp716-upgrade
board=$(cat /tmp/sysinfo/board_name 2>/dev/null) || fail 'Cannot identify the device'
[ "$board" = 'yunxm,mp716' ] && [ "$(read_field board "$record")" = "$board" ] ||
	fail 'Acceptance record is for a different board'
revision=$(read_field hardware_revision "$dir/device.profile") || fail 'Missing hardware revision'
normalized=$(printf '%s' "$revision" | tr 'A-Z' 'a-z')
case "$normalized" in
	''|*[!a-z0-9._-]*|ci-lab|test|*-test|placeholder|todo|changeme|unverified|unknown|none|mp716|mt7628|mtk-apsoc-demo|validated-revision)
		fail 'Register the confirmed hardware revision before enabling production flashing' ;;
esac
[ "${#revision}" -le 32 ] && [ "$(read_field hardware_revision "$record")" = "$revision" ] ||
	fail 'Acceptance record does not match the hardware revision'
[ "$(read_field platform_validation "$record")" = 'PASS' ] ||
	fail 'Platform acceptance must pass'
case "$(read_field serial_recovery "$record")" in
	PASS) gate=serial-recovery-verified ;;
	NOT_VERIFIED)
		[ "$(cat "$dir/recovery-policy" 2>/dev/null)" = 'operator-waived' ] ||
			fail 'Serial recovery is not verified and no operator waiver is registered'
		gate=operator-approved
		;;
	*) fail 'Expected a passed recovery test or a registered waiver for unverified recovery' ;;
esac
[ -f "$dir/upgrade.pub" ] && [ "$(wc -c < "$dir/upgrade.pub")" -eq 32 ] ||
	fail 'Missing the registered Ed25519 release public key'
digest=$(sha256sum "$dir/upgrade.pub") || fail 'Cannot hash the release public key'
digest=${digest%% *}
[ "$(read_field release_key_sha256 "$record")" = "$digest" ] ||
	fail 'Acceptance record does not match the installed release public key'

marker=$(mktemp "$dir/.production-release.XXXXXX")
trap 'rm -f "$marker"' EXIT
printf '%s\n' "$digest" > "$marker"
chmod 644 "$marker"
printf '%s\n' "$gate" > "$dir/flash-gate"
printf '%s\n' confirmed > "$dir/platform"
printf '%s\n' production > "$dir/upgrade-policy"
chmod 644 "$dir/flash-gate" "$dir/platform" "$dir/upgrade-policy"
rm -f /etc/mp716/allow-flash-upgrade
mv -f "$marker" "$dir/production-release.sha256"
printf 'OK production flash gate open (%s, release key verified)\n' "$gate"
