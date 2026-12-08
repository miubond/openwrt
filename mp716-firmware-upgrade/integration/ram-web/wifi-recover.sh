#!/bin/sh

[ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = yunxm,mp716 ] || exit 0
[ -n "$(awk -F: '$1 == "root" { print $2; exit }' /etc/shadow)" ] || exit 0

radio_enabled() {
	[ "$(uci -q get wireless.radio0)" = wifi-device ] &&
	[ "$(uci -q get wireless.default_radio0)" = wifi-iface ] &&
	[ "$(uci -q get wireless.radio0.disabled)" != 1 ] &&
	[ "$(uci -q get wireless.default_radio0.disabled)" != 1 ]
}

ap_start_reported_error() {
	logread 2>/dev/null | awk '
		/netifd: radio0 .*(PHY is undefined for device|MP716 setup waiting for the onboard PHY)/ { pending = 1 }
		/hostapd: hostapd\.add_iface failed for phy phy0 ifname=phy0-ap0/ { pending = 1 }
		/hostapd: phy0-ap0: AP-ENABLED/ { failed = pending; pending = 0; enabled = 1 }
		/hostapd: nl80211: nl80211_recv_beacons->nl_recvmsgs failed: -5$/ && enabled {
			failed = 1; pending = 1
		}
		END { exit !failed }
	'
}

ap_client_state() {
	local reply
	reply=$(ubus -t 3 call hostapd.phy0-ap0 get_clients 2>/dev/null) || return 2
	printf '%s' "$reply" | /usr/bin/ucode -e '
		import { stdin } from "fs";
		let clients = json(stdin.read("all"))?.clients;
		if (type(clients) != "object") exit(2);
		exit(length(keys(clients)) != 0 ? 1 : 0);
	' 2>/dev/null
}

cpu_ready_for_radio_restart() {
	local label user nice system idle iowait irq softirq steal rest total elapsed idle_elapsed
	read -r label user nice system idle iowait irq softirq steal rest </proc/stat || return 1
	[ "$label" = cpu ] || return 1
	total=$((user + nice + system + idle + iowait + irq + softirq + steal))
	elapsed=$((total - last_cpu_total))
	idle_elapsed=$((idle - last_cpu_idle))
	[ "$last_cpu_total" -gt 0 ] || elapsed=0
	last_cpu_total=$total
	last_cpu_idle=$idle
	[ "$elapsed" -gt 0 ] && [ "$((idle_elapsed * 2))" -ge "$elapsed" ]
}

# An AP can reach ENABLED after a failed startup and still fail to broadcast.
# Wait for boot-time CPU contention to ease before restarting the idle AP once.
radio_enabled || exit 0
poll=0
retries=0
up_polls=0
quiet_polls=0
last_cpu_total=0
last_cpu_idle=0
while [ "$poll" -lt 84 ]; do
	sleep 5
	poll=$((poll + 1))
	radio_enabled || exit 0
	status=$(ubus -t 3 call network.wireless status 2>/dev/null) || continue
	if [ "$(jsonfilter -s "$status" -e '@.radio0.up')" = true ]; then
		ap=$(ubus -t 3 call hostapd.phy0-ap0 get_status 2>/dev/null) || ap=''
		if [ -z "$ap" ] || [ "$(jsonfilter -s "$ap" -e '@.status')" != ENABLED ]; then
			up_polls=0
			quiet_polls=0
			last_cpu_total=0
			continue
		fi
		up_polls=$((up_polls + 1))
		[ "$up_polls" -ge 4 ] || continue
		ap_start_reported_error || exit 0
		if ! cpu_ready_for_radio_restart; then
			quiet_polls=0
			continue
		fi
		quiet_polls=$((quiet_polls + 1))
		[ "$quiet_polls" -ge 2 ] || continue
		ap_client_state
		case $? in
			0) ;;
			1) exit 0 ;;
			*) continue ;;
		esac
		radio_enabled || exit 0
		logger -t mp716-wifi-recover 'Restarting idle radio0 after wireless startup errors and CPU recovery'
		/sbin/wifi down radio0 || exit 1
		for wait in 1 2 3 4 5 6; do
			[ -e /sys/class/net/phy0-ap0 ] || break
			sleep 5
		done
		radio_enabled || exit 0
		/sbin/wifi up radio0
		exit $?
	fi
	up_polls=0
	quiet_polls=0
	last_cpu_total=0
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
