#!/bin/sh

[ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = yunxm,mp716 ] || exit 0
[ -n "$(awk -F: '$1 == "root" { print $2; exit }' /etc/shadow)" ] || exit 0

radio_enabled() {
	[ "$(uci -q get wireless.radio0)" = wifi-device ] &&
	[ "$(uci -q get wireless.default_radio0)" = wifi-iface ] &&
	[ "$(uci -q get wireless.radio0.disabled)" != 1 ] &&
	[ "$(uci -q get wireless.default_radio0.disabled)" != 1 ]
}

beacon_failed() {
	logread 2>/dev/null | awk '
		/hostapd: .*phy0-ap0: AP-DISABLED/ { failed = 0 }
		/hostapd: .*nl80211_recv_beacons.*failed: -5([[:space:]]|$)/ { failed = 1 }
		END { exit !failed }
	'
}

idle_ap_with_beacon_failure() {
	beacon_failed || return 1
	[ "$(cat /sys/class/net/phy0-ap0/statistics/tx_packets 2>/dev/null)" = 0 ] || return 1
	local clients
	clients=$(ubus -t 3 call hostapd.phy0-ap0 get_clients 2>/dev/null) || return 1
	jsonfilter -s "$clients" -e '@.clients' | grep -Eq '^[[:space:]]*\{[[:space:]]*\}[[:space:]]*$'
}

radio_enabled || exit 0
poll=0
retries=0
enabled_polls=0
beacon_polls=0
beacon_retried=0
while [ "$poll" -lt 84 ]; do
	sleep 5
	poll=$((poll + 1))
	radio_enabled || exit 0
	status=$(ubus -t 3 call network.wireless status 2>/dev/null) || continue
	if [ "$(jsonfilter -s "$status" -e '@.radio0.up')" = true ]; then
		ap=$(ubus -t 3 call hostapd.phy0-ap0 get_status 2>/dev/null) || ap=''
		if [ -z "$ap" ] || [ "$(jsonfilter -s "$ap" -e '@.status')" != ENABLED ]; then
			enabled_polls=0
			beacon_polls=0
			continue
		fi
		enabled_polls=$((enabled_polls + 1))
		if idle_ap_with_beacon_failure; then
			beacon_polls=$((beacon_polls + 1))
			[ "$beacon_polls" -ge 2 ] || continue
			if [ "$beacon_retried" -eq 1 ]; then
				logger -t mp716-wifi-recover 'Beacon failure persists after restarting radio0'
				exit 1
			fi
			beacon_retried=1
			beacon_polls=0
			enabled_polls=0
			logger -t mp716-wifi-recover 'Restarting idle radio0 after beacon failure with zero transmitted packets'
			/sbin/wifi down radio0
			/sbin/wifi up radio0
			sleep 20
		else
			beacon_polls=0
			[ "$enabled_polls" -lt 6 ] || exit 0
		fi
		continue
	fi
	enabled_polls=0
	beacon_polls=0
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
