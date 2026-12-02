#!/bin/sh
# Product configuration reset. Retain cloud policy through the merged filesystem;
# firstboot would erase both the local settings and that policy.
set -eu
umask 077
[ -d /overlay/upper ] && [ -d /rom/etc/config ] || exit 1
mkdir /tmp/mp716-cloud-reset.lock || exit 1
trap 'rmdir /tmp/mp716-cloud-reset.lock' EXIT
for service in mp716-cloud-report mp716-vpn mp716-admin; do
	[ ! -x "/etc/init.d/$service" ] || "/etc/init.d/$service" stop
done
for file in /etc/config/*; do
	[ "${file##*/}" != mp716_cloud ] || continue
	[ ! -f "$file" ] || rm -f -- "$file"
done
for file in /rom/etc/config/*; do
	[ "${file##*/}" != mp716_cloud ] || continue
	[ ! -f "$file" ] || cp -p "$file" /etc/config/
done
# Local administration owns these paths. /etc/mp716-cloud is never removed.
rm -rf /etc/mp716-vpn /etc/dropbear /root/.ssh
for file in /etc/mp716-admin/* /etc/mp716-admin/.[!.]*; do
	[ "${file##*/}" != factory-reset-marker ] || continue
	[ ! -e "$file" ] || rm -rf -- "$file"
done
for file in shadow passwd group; do
	[ ! -f "/rom/etc/$file" ] || cp -p "/rom/etc/$file" "/etc/$file"
done
mkdir -p /etc/uci-defaults
for file in /rom/etc/uci-defaults/*; do
	[ ! -f "$file" ] || cp -p "$file" /etc/uci-defaults/
done
sync
if [ "${1:-}" = --reboot ]; then /sbin/reboot; fi
