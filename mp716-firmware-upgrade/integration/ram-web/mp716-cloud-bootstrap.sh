#!/bin/sh
# Re-apply production cloud UCI defaults on running routers (hotfix / deploy).
set -e
[ -f /etc/config/mp716_cloud ] || exit 0
changed=0
if [ "$(uci -q get mp716_cloud.main.enabled)" != '1' ]; then
	uci set mp716_cloud.main.enabled='1'
	changed=1
fi
url="$(uci -q get mp716_cloud.main.report_url)"
if [ -z "$url" ]; then
	uci set mp716_cloud.main.report_url='https://vpn.x.cloudlink.hk/api/v1/router/report'
	changed=1
fi
if [ "$(uci -q get mp716_cloud.main.factory_imei_fallback)" != '1' ]; then
	uci set mp716_cloud.main.factory_imei_fallback='1'
	changed=1
fi
secret_file='/etc/mp716-upgrade/router-report.secret'
if [ -f "$secret_file" ] && [ -s "$secret_file" ]; then
	cur="$(uci -q get mp716_cloud.main.secret)"
	if [ -z "$cur" ]; then
		secret="$(tr -d '\r\n' < "$secret_file" | head -c 256)"
		if [ -n "$secret" ]; then
			uci set mp716_cloud.main.secret="$secret"
			changed=1
		fi
	fi
fi
[ "$changed" = 1 ] && uci commit mp716_cloud
chmod 600 /etc/config/mp716_cloud 2>/dev/null || true
exit 0