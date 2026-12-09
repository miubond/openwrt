#!/bin/sh

[ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = yunxm,mp716 ] || exit 0
[ -n "$(awk -F: '$1 == "root" { print $2; exit }' /etc/shadow)" ] || exit 0

radio_enabled() {
	[ "$(uci -q get wireless.radio0)" = wifi-device ] &&
	[ "$(uci -q get wireless.default_radio0)" = wifi-iface ] &&
	[ "$(uci -q get wireless.radio0.disabled)" != 1 ] &&
	[ "$(uci -q get wireless.default_radio0.disabled)" != 1 ]
}

# Retry only a current netifd setup failure. Startup and teardown logs can
# outlast the failure and otherwise cause a second outage after AP recovery.
radio_enabled || exit 0
poll=0
retries=0
while [ "$poll" -lt 84 ]; do
	sleep 5
	poll=$((poll + 1))
	radio_enabled || exit 0
	status=$(ubus -t 3 call network.wireless status 2>/dev/null) || continue
	if [ "$(jsonfilter -s "$status" -e '@.radio0.up')" = true ]; then
		ap=$(ubus -t 3 call hostapd.phy0-ap0 get_status 2>/dev/null) || ap=''
		[ -n "$ap" ] && [ "$(jsonfilter -s "$ap" -e '@.status')" = ENABLED ] && exit 0
		continue
	fi
	[ "$(jsonfilter -s "$status" -e '@.radio0.retry_setup_failed')" = true ] || continue
	[ "$(jsonfilter -s "$status" -e '@.radio0.pending')" = false ] || continue
	[ -e /sys/class/ieee80211/phy0/index ] || continue
	[ "$(ubus -t 3 list hostapd 2>/dev/null)" = hostapd ] || continue
	if [ "$retries" -eq 2 ]; then
		logger -t mp716-wifi-recover 'radio0 still failed after boot recovery retries'
		exit 1
	fi
	retries=$((retries + 1))
	logger -t mp716-wifi-recover "Retrying radio0 after netifd setup failure (attempt $retries)"
	/sbin/wifi up radio0
	sleep 20
done
