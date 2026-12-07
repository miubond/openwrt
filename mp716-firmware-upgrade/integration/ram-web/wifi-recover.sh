#!/bin/sh

[ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = yunxm,mp716 ] || exit 0
[ -n "$(awk -F: '$1 == "root" { print $2; exit }' /etc/shadow)" ] || exit 0

radio_enabled() {
	[ "$(uci -q get wireless.radio0)" = wifi-device ] &&
	[ "$(uci -q get wireless.default_radio0)" = wifi-iface ] &&
	[ "$(uci -q get wireless.radio0.disabled)" != 1 ] &&
	[ "$(uci -q get wireless.default_radio0.disabled)" != 1 ]
}

ap_start_reported_beacon_error() {
	logread 2>/dev/null | awk '
		/hostapd: hostapd\.add_iface failed for phy phy0 ifname=phy0-ap0/ { failed = 1 }
		/hostapd: phy0-ap0: AP-ENABLED/ { enabled = failed; beacon_error = 0 }
		/hostapd: nl80211: nl80211_recv_beacons->nl_recvmsgs failed: -5$/ && enabled { beacon_error = 1 }
		END { exit !beacon_error }
	'
}

ap_has_no_clients() {
	local reply clients
	reply=$(ubus -t 3 call hostapd.phy0-ap0 get_clients 2>/dev/null) || return 1
	clients=$(jsonfilter -s "$reply" -e '@.clients' | tr -d '[:space:]')
	[ "$clients" = '{}' ]
}

# Give netifd its normal retries. A failed hostapd startup can also leave an
# enabled AP with a beacon error. Cycle that radio once if it has no clients.
radio_enabled || exit 0
poll=0
retries=0
up_polls=0
while [ "$poll" -lt 84 ]; do
	sleep 5
	poll=$((poll + 1))
	radio_enabled || exit 0
	status=$(ubus -t 3 call network.wireless status 2>/dev/null) || continue
	if [ "$(jsonfilter -s "$status" -e '@.radio0.up')" = true ]; then
		ap=$(ubus -t 3 call hostapd.phy0-ap0 get_status 2>/dev/null) || ap=''
		if [ -z "$ap" ] || [ "$(jsonfilter -s "$ap" -e '@.status')" != ENABLED ]; then
			up_polls=0
			continue
		fi
		up_polls=$((up_polls + 1))
		[ "$up_polls" -ge 4 ] || continue
		ap_start_reported_beacon_error && ap_has_no_clients || exit 0
		logger -t mp716-wifi-recover 'Restarting radio0 after hostapd startup and beacon errors'
		/sbin/wifi down radio0 || :
		for wait in 1 2 3 4 5 6; do
			[ -e /sys/class/net/phy0-ap0 ] || break
			sleep 5
		done
		radio_enabled || exit 0
		/sbin/wifi up radio0
		exit $?
	fi
	up_polls=0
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
