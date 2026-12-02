#!/bin/bash
# BEGIN NATIVE ROOTFS CLOSURE
# Inspect the final CPIO and SquashFS with the same dependency contract. Package
# selection alone cannot prove that an overlay, plugin or rc.d policy was shipped.
native_entries=(usr/sbin/uhttpd sbin/rpcd usr/bin/ucode usr/bin/jsonfilter
	usr/lib/ucode/fs.so usr/lib/ucode/ubus.so usr/lib/ucode/uci.so
	www/index.html www/mp716/index.html www/cgi-bin/mp716
	etc/init.d/mp716-admin etc/init.d/mp716-vpn etc/init.d/mp716-timefix etc/init.d/mp716-cloud-report
	etc/rc.d/S18mp716-admin etc/rc.d/S59mp716-vpn etc/rc.d/S99mp716-timefix
	etc/config/mp716_cloud etc/uci-defaults/99-mp716-cloud-report
	etc/config/dropbear etc/init.d/dropbear etc/rc.d/S19dropbear usr/sbin/dropbear
	etc/uci-defaults/95-mp716-ssh-lan
	etc/uci-defaults/98-mp716-014-migration usr/share/mp716/stock-014-migration.uc usr/share/mp716/stock-014-web.uc
	etc/uci-defaults/94-mp716-port-map-defaults etc/uci-defaults/97-mp716-wireless-defaults
	etc/uci-defaults/98-mp716-admin etc/mp716-build.version etc/mp716-build.date
	usr/share/mp716/port-map-chassis-default.json usr/share/mp716/mp716-port-map-defaults.sh
	usr/share/mp716/build-meta.uc
	lib/upgrade/keep.d/mp716-admin lib/upgrade/mp716-config.allow
	lib/preinit/79_mp716_upgrade_config usr/share/rpcd/acl.d/mp716.json
	usr/sbin/mp716-package-verify usr/sbin/mp716-upgraded usr/sbin/mp716-dhcp-discover
	usr/sbin/mp716-sysupgrade etc/init.d/mp716-sysupgrade etc/rc.d/S95mp716-sysupgrade
	usr/sbin/mp716-cloud-agent usr/bin/resolveip etc/init.d/sqm
	etc/rc.button/reset
	etc/board.d/03_mp716_ram_web
	usr/sbin/pppd usr/sbin/pptpd usr/sbin/pptpctrl usr/sbin/xl2tpd usr/sbin/xl2tpd-control
	usr/sbin/openvpn usr/lib/ipsec/starter usr/lib/ipsec/charon usr/lib/ipsec/stroke
	lib/netifd/proto/ppp.sh lib/netifd/proto/l2tp.sh lib/netifd/proto/wireguard.sh usr/bin/wg
	lib/netifd/ppp-up lib/netifd/ppp-down etc/ppp/options.pptp etc/ppp/chap-secrets)
for module in httpd admin admin-state admin-tick apply-task network-values system-values dispatch capabilities \
	system-admin system-apply diagnostics firewall-admin network-services network-routes network-qos \
	physical-ports vpn vpn-config vpn-runtime vpn-render vpn-hook vpn-services vpn-health wireguard wg-health \
	wg-reconnect firmware-job firmware-verify-task firmware-boot-confirm upgrade-policy auth-bootstrap \
	cloud-report-lib cloud-report; do
	native_entries+=("usr/share/mp716/$module.uc")
done
native_entries+=(usr/share/mp716/native-routes.json
	etc/hotplug.d/net/40-mp716-uplink etc/uci-defaults/99-mp716-uplink-defaults)
for hook in diagnostic-worker vpn-ppp-up vpn-ppp-down vpn-openvpn-up vpn-openvpn-down timefix \
	cloud-report-io cloud-report-loop cloud-factory-reset mp716-uplink; do
	native_entries+=("usr/share/mp716/$hook.sh")
done
native_patterns=()
for plugin in pptp pppoe pppol2tp; do
	native_patterns+=("usr/lib/pppd/[^/]+/$plugin\\.so")
done
# strongswan-isakmp's dependency closure plus the explicitly selected KDF/SHA2.
for plugin in nonce aes des gmpdh hmac kdf kernel-netlink md5 mgf1 pubkey random sha1 sha2 socket-default stroke updown; do
	native_entries+=("usr/lib/ipsec/plugins/libstrongswan-$plugin.so" "etc/strongswan.d/charon/$plugin.conf")
done
for module in ppp_generic ppp_async pppox pppoe pptp ppp_mppe gre ip_gre \
	l2tp_core l2tp_netlink l2tp_ppp tun xfrm_user esp4 nft_xfrm wireguard; do
	native_patterns+=("lib/modules/[^/]+/$module\\.ko(\\.(xz|zst|gz))?")
done
check_native_rootfs() {
	local listing="$1" prefix="$2" entry pattern
	for entry in "${native_entries[@]}"; do
		grep -Fxq "$prefix$entry" "$listing" || {
			echo "Missing native rootfs entry: $entry" >&2; return 2;
		}
	done
	for pattern in "${native_patterns[@]}"; do
		grep -Eq "^$prefix$pattern$" "$listing" || {
			echo "Missing native rootfs dependency: $pattern" >&2; return 2;
		}
	done
	if grep -Eq "^${prefix}etc/rc.d/[SK][0-9]+(pptpd|xl2tpd|openvpn|ipsec)$" "$listing"; then
		echo 'Stock VPN service autostart conflicts with mp716-vpn ownership.' >&2; return 2
	fi
}
# END NATIVE ROOTFS CLOSURE
# RAM-only WireGuard bundle for a running image of the same kernel: insmod and
# overlay mounts under /tmp via scripts/wg-ram-overlay.sh, never written to flash.
