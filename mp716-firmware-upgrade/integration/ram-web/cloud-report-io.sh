#!/bin/sh
# Exchange one synthetic report JSON line with a loopback test server.
# Usage: cloud-report-io.sh auto|tcp|http HOST TCP_PORT HTTP_PORT SECRET_FILE BODY_FILE HTTP_PATH
set -e
mode=${1:-auto}
host=$2
tcp_port=$3
http_port=$4
secret_file=$5
body_file=$6
http_path=${7:-/api/v1/router/report}

case "$host" in
	127.0.0.1) ;;
	*) echo 'Plaintext report transport is restricted to loopback tests' >&2; exit 1 ;;
esac
for port in "$tcp_port" "$http_port"; do
	case "$port" in ''|*[!0-9]*) echo 'Invalid report port' >&2; exit 2 ;; esac
done
case "$http_path" in
	/*) ;;
	*) echo 'Invalid report path' >&2; exit 2 ;;
esac

[ -f "$body_file" ] || {
	echo "usage: $0 auto|tcp|http HOST TCP_PORT HTTP_PORT SECRET_FILE BODY_FILE [HTTP_PATH]" >&2
	exit 2
}

body=$(tr -d '\r\n' <"$body_file")
[ -n "$body" ] || { echo "empty body" >&2; exit 2; }
secret=
[ -f "$secret_file" ] && secret=$(cat "$secret_file")

tcp_exchange() {
	local bin out
	if command -v nc >/dev/null 2>&1; then
		bin=nc
	elif busybox 2>/dev/null | grep -qw nc; then
		bin="busybox nc"
	else
		return 1
	fi
	out=$(printf '%s\n' "$body" | $bin -w 30 "$host" "$tcp_port" 2>/dev/null) || return 1
	printf '%s\n' "$out" | head -n 1
	return 0
}

http_exchange() {
	local url
	url="http://${host}:${http_port}${http_path}"
	# Loopback fixtures must stay on loopback even with proxy or curl settings.
	set -- --proto '=http' --noproxy '*' --max-redirs 0 --max-time 30 \
		--silent --show-error --fail --header 'Content-Type: application/json'
	[ -z "$secret" ] || set -- "$@" --header "X-Router-Secret: $secret"
	printf '%s' "$body" | curl -q "$@" --data-binary @- -- "$url"
}

case "$mode" in
	tcp)
		tcp_exchange || { echo "tcp failed" >&2; exit 1; }
		;;
	http)
		http_exchange || { echo "http failed" >&2; exit 1; }
		;;
	auto|*)
		if tcp_exchange; then
			exit 0
		fi
		http_exchange || { echo "tcp and http failed" >&2; exit 1; }
		;;
esac
