#!/bin/sh
# Keep Type-C / USB ethernet uplinks equivalent to wired WAN:
# same DHCP client, same firewall wan zone, dedicated metric.
# Wired remains network.wan (eth0.2, metric 10). USB/Type-C use wan_usb (metric 20).
ACTION=${1:-$ACTION}
DEV=${2:-$INTERFACE}

set_default() {
	uci -q get "$1" >/dev/null 2>&1 || uci set "$1=$2"
}

ensure_uci() {
	set_default network.wan_usb interface || return 1
	set_default network.wan_usb.proto dhcp || return 1
	set_default network.wan_usb.metric 20 || return 1
	set_default network.wan_usb.peerdns 1 || return 1
	set_default network.wan_usb.auto 0 || return 1
	uci -q get network.wan >/dev/null 2>&1 && {
		set_default network.wan.metric 10 || return 1
	}

	# Respect an active global WireGuard DNS guard even if this is the first USB attach.
	if [ "$(uci -q get firewall.mp716_vpn_wgc_nowan.target)" = REJECT ] &&
		[ -n "$(uci -q get network.mp716wgc.dns)" ] &&
		[ "$(uci -q get network.wan_usb.peerdns)" != 0 ]; then
		uci set network.wan_usb.mp716_wg_hold_peerdns=1 || return 1
		uci set network.wan_usb.peerdns=0 || return 1
	fi

	# Attach wan_usb to firewall wan zone (same NAT / forward policy as wired).
	zone=$(uci -q show firewall 2>/dev/null | sed -n "s/^firewall\.\\(@zone\[[0-9][0-9]*\]\)\.name='wan'$/\\1/p" | head -n1)
	[ -n "$zone" ] || return 0
	case " $(uci -q get "$zone.network" 2>/dev/null) " in
		*" wan_usb "*) ;;
		*) uci add_list "$zone.network"=wan_usb ;;
	esac
}

if [ "$ACTION" = defaults ]; then
	ensure_uci && uci commit network && uci -q commit firewall
	exit $?
fi

case "$DEV" in
	eth0|eth0.*|br-lan|lo|gre*|erspan*|phy*|wlan*|ra*|apcli*|mp716*|wwan*|tun*|wg*) exit 0 ;;
	usb*|eth[1-9]*|enx*|enp*|rndis*|cdc*) ;;
	*) exit 0 ;;
esac

case "$ACTION" in
	add|register)
		[ -d "/sys/class/net/$DEV" ] || exit 0
		ensure_uci || exit 1
		uci set network.wan_usb.device="$DEV"
		uci set network.wan_usb.auto='1'
		uci commit network
		uci -q commit firewall || true
		ubus call network reload >/dev/null 2>&1 || true
		ifup wan_usb >/dev/null 2>&1 || ubus call network.interface.wan_usb up >/dev/null 2>&1 || true
		logger -t mp716-uplink "USB/Type-C uplink $DEV bound to wan_usb"
		;;
	remove|unregister)
		cur=$(uci -q get network.wan_usb.device 2>/dev/null || true)
		[ "$cur" = "$DEV" ] || exit 0
		ifdown wan_usb >/dev/null 2>&1 || true
		uci -q delete network.wan_usb.device
		uci commit network
		ubus call network reload >/dev/null 2>&1 || true
		logger -t mp716-uplink "USB/Type-C uplink $DEV unbound"
		;;
esac
exit 0
