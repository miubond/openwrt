#!/bin/sh
# Optional HTTP smoke against the lab report API (does not require device).
# Usage: cloud-report-http-smoke.sh [BASE_URL]
set -e
BASE=${1:-http://vpn.x.cloudlink.hk}
URL="$BASE/api/v1/router/report"
BODY='{"IMEI":"860000000000001","MAC":"AA:BB:CC:DD:EE:FF","amound_start":0,"amound_end":10,"ssid":"Router-WiFi","key":"cGFzc3dvcmQ=","hidden":0,"conn_cnt":1,"gateway_ipaddr":"192.168.1.1","limitspeed":0,"serial_num":0,"vpn_account":"","vpn_key":"","vpn_status":0}'
echo "POST $URL"
if command -v curl >/dev/null 2>&1; then
	curl -sS -X POST "$URL" -H 'Content-Type: application/json' -d "$BODY"
	echo
	exit 0
fi
if command -v wget >/dev/null 2>&1; then
	wget -q -O - --header='Content-Type: application/json' --post-data="$BODY" "$URL"
	echo
	exit 0
fi
echo "need curl or wget" >&2
exit 2
