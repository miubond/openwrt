#!/bin/bash
# BEGIN NATIVE ROOTFS CLOSURE
# Inspect the final CPIO and SquashFS with the same dependency contract. Package
# selection alone cannot prove that an overlay, plugin or rc.d policy was shipped.
native_entries=(usr/sbin/uhttpd sbin/rpcd usr/bin/ucode usr/bin/jsonfilter
	usr/sbin/iw usr/sbin/wpad sbin/wifi lib/firmware/mt7628_e1.bin lib/firmware/mt7628_e2.bin
	usr/lib/ucode/fs.so usr/lib/ucode/ubus.so usr/lib/ucode/uci.so
	usr/lib/ucode/uclient.so usr/lib/ucode/uloop.so lib/libustream-ssl.so etc/ssl/certs/ca-certificates.crt
	www/index.html www/mp716/index.html www/cgi-bin/mp716
	etc/init.d/mp716-admin etc/init.d/mp716-vpn etc/init.d/mp716-timefix etc/init.d/mp716-cloud-report
	etc/rc.d/S18mp716-admin etc/rc.d/S59mp716-vpn etc/rc.d/S99mp716-timefix etc/rc.d/S99mp716-cloud-report
	etc/init.d/mp716-wifi-recover etc/rc.d/S98mp716-wifi-recover usr/share/mp716/wifi-recover.sh
	etc/config/mp716_cloud etc/uci-defaults/99-mp716-cloud-report
	etc/config/dropbear etc/init.d/dropbear etc/rc.d/S19dropbear usr/sbin/dropbear
	etc/uci-defaults/95-mp716-ssh-lan
	etc/uci-defaults/98-mp716-014-migration usr/share/mp716/stock-014-migration.uc usr/share/mp716/stock-014-web.uc usr/share/mp716/mp716-stock-web-rpcd.sh
	etc/uci-defaults/94-mp716-port-map-defaults etc/uci-defaults/97-mp716-admin-upgrade-retain etc/uci-defaults/97-mp716-wireless-defaults
	etc/uci-defaults/98-mp716-admin etc/mp716-build.version etc/mp716-build.date
	usr/share/mp716/port-map-chassis-default.json usr/share/mp716/mp716-port-map-defaults.sh usr/share/mp716/mp716-upgrade-keep-sync.sh
	usr/share/mp716/build-meta.uc
	lib/upgrade/keep.d/mp716-admin lib/upgrade/mp716-config.allow
	lib/preinit/79_mp716_upgrade_config usr/share/rpcd/acl.d/mp716.json
	usr/sbin/mp716-package-verify usr/sbin/mp716-upgraded usr/sbin/mp716-dhcp-discover
	usr/sbin/mp716-sysupgrade etc/init.d/mp716-sysupgrade etc/rc.d/S95mp716-sysupgrade
	usr/sbin/mp716-cloud-agent usr/bin/resolveip etc/init.d/sqm
	sbin/uqmi lib/netifd/proto/qmi.sh lib/netifd/proto/wwan.sh
	etc/rc.button/reset
	etc/board.d/03_mp716_ram_web
	usr/sbin/pppd usr/sbin/openvpn etc/init.d/openvpn
	lib/netifd/proto/ppp.sh lib/netifd/proto/wireguard.sh usr/bin/wg
	lib/netifd/ppp-up lib/netifd/ppp-down)
for module in httpd admin admin-state admin-tick apply-task network-values system-values dispatch capabilities \
	system-admin system-apply diagnostics firewall-admin network-services network-routes network-qos \
	physical-ports vpn vpn-config vpn-runtime vpn-render vpn-hook vpn-services vpn-health vpn-prune vpn-retired wireguard wg-health \
	wg-reconnect firmware-job firmware-apply firmware-verify-task firmware-boot-confirm factory-recovery recovery-supervisor upgrade-policy auth-bootstrap \
	cloud-report-lib cloud-https modem-imei cloud-report; do
	native_entries+=("usr/share/mp716/$module.uc")
done
native_entries+=(usr/share/mp716/native-routes.json
	etc/hotplug.d/net/40-mp716-uplink etc/uci-defaults/99-mp716-uplink-defaults
	etc/hotplug.d/iface/95-mp716-cloud-report etc/hotplug.d/tty/95-mp716-cloud-report
	etc/hotplug.d/usbmisc/95-mp716-cloud-report)
for hook in diagnostic-worker vpn-openvpn-up vpn-openvpn-down timefix \
	cloud-report-io cloud-report-loop cloud-factory-reset mp716-uplink; do
	native_entries+=("usr/share/mp716/$hook.sh")
done
native_patterns=('usr/lib/pppd/[^/]+/pppoe\.so')
for module in cfg80211 mac80211 mt76 mt7603e ppp_generic pppox pppoe tun wireguard \
	ehci-hcd ehci-platform ohci-hcd ohci-platform usbnet qmi_wwan cdc-wdm \
	usbserial usb_wwan option cdc-acm; do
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
	if grep -Eq "^${prefix}(usr/sbin/(pptpd|pptpctrl|xl2tpd|xl2tpd-control|ipsec)|usr/lib/ipsec/(starter|charon|stroke|plugins/.*)|usr/lib/pppd/[^/]+/(pptp|pppol2tp)\.so|lib/modules/[^/]+/(pptp|l2tp_ppp|l2tp_core)\.ko(\.(xz|zst|gz))?)$" "$listing"; then
		echo 'Removed PPTP, L2TP or IPsec runtime is present in the native image.' >&2; return 2
	fi
}

check_native_rootfs_access() {
	local listing="$1" prefix="$2"
	local directories='bin etc etc/config etc/init.d etc/rc.d lib sbin usr usr/bin usr/sbin usr/share usr/share/mp716 var www www/cgi-bin www/mp716'
	local public_traverse='bin etc etc/config lib sbin usr var www www/cgi-bin www/mp716'
	local executables='bin/busybox usr/bin/ucode usr/sbin/wpad usr/sbin/dnsmasq usr/sbin/uhttpd usr/sbin/mp716-cloud-agent www/cgi-bin/mp716'
	local readable='www/index.html www/mp716/index.html usr/share/mp716/cloud-report.uc etc/mp716-build.version'
	awk -v prefix="$prefix" -v directories="$directories" -v public_traverse="$public_traverse" \
		-v executables="$executables" -v readable="$readable" '
		function expect(paths, kind, n, i, path) {
			n = split(paths, path, " ")
			for (i = 1; i <= n; i++) required[prefix path[i]] = kind
		}
		function traversable(mode) {
			return substr(mode, 1, 1) == "d" && substr(mode, 10, 1) ~ /^[xt]$/
		}
		BEGIN {
			expect(directories, "dx")
			expect(executables, "-x")
			expect(readable, "-r")
			if (prefix != "") required[substr(prefix, 1, length(prefix) - 1)] = "dx"
		}
		function mark_public(name, mode) {
			split(public_traverse, paths, " ")
			for (i = 1; i <= length(paths); i++) {
				if (name == prefix paths[i]) {
					public_seen[name] = mode
				}
			}
			if (prefix != "" && name == substr(prefix, 1, length(prefix) - 1)) {
				public_seen[name] = mode
			}
		}
		BEGIN {
			split(public_traverse, paths, " ")
			for (i = 1; i <= length(paths); i++) public_required[prefix paths[i]] = 1
			if (prefix != "") public_required[substr(prefix, 1, length(prefix) - 1)] = 1
		}
		{
			link = substr($1, 1, 1) == "l" && $(NF - 1) == "->"
			name = link ? $(NF - 2) : $NF
			if (prefix == "" && (name == "." || name == "./" || name == "/")) {
				# CPIO can omit the implicit root directory created by the
				# kernel. Check any entry that explicitly sets its mode.
				public_required["."] = 1
				public_seen["."] = $1
			}
			sub(/^\.\//, "", name)
			if (link) {
				if (name == prefix "var" && ($NF == "tmp" || $NF == "./tmp" || $NF == "/tmp"))
					var_uses_tmp = 1
				next
			}
			if (name == prefix "tmp") tmp_mode = $1
			if (substr($1, 1, 1) == "d") mark_public(name, $1)
			if (!(name in required) || substr($1, 1, 1) != substr(required[name], 1, 1)) next
			bit = substr(required[name], 2, 1)
			if (required[name] == "dx" ? traversable($1) : substr($1, bit == "x" ? 10 : 8, 1) == bit)
				valid[name] = 1
		}
		END {
			if (var_uses_tmp && tmp_mode != "") {
				public_seen[prefix "var"] = tmp_mode
				if (traversable(tmp_mode)) valid[prefix "var"] = 1
			}
			failed = 0
			for (name in required) {
				if (name in valid) continue
				print "Native rootfs path inaccessible to services: " name > "/dev/stderr"
				failed = 1
			}
			for (name in public_required) {
				if (!(name in public_seen)) {
					print "Native rootfs public directory missing from listing: " name > "/dev/stderr"
					failed = 1
					continue
				}
				mode = public_seen[name]
				if (!traversable(mode)) {
					print "Native rootfs directory lacks world traverse (other+x): " name " (" mode ")" > "/dev/stderr"
					failed = 1
				}
			}
			exit failed
		}
	' "$listing"
}
# END NATIVE ROOTFS CLOSURE
# RAM-only WireGuard bundle for a running image of the same kernel: insmod and
# overlay mounts under /tmp via scripts/wg-ram-overlay.sh, never written to flash.
