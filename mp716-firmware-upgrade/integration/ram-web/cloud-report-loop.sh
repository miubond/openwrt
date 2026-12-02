#!/bin/sh
# Lifecycle:
#   boot -> restore persistent config/traffic (serial_num=0)
#   wait WAN -> TCP connect -> send JSON -> recv/validate -> apply command
#   sleep nexttime -> loop; on disconnect backoff reconnect
UCODE=/usr/bin/ucode
S=/usr/share/mp716/cloud-report.uc
IO=/usr/share/mp716/cloud-report-io.sh
TMP=/tmp/mp716-cloud
LOGTAG=mp716-cloud-report

log() { logger -t "$LOGTAG" "$*"; }

mkdir -p "$TMP"
chmod 700 "$TMP" 2>/dev/null || true

log 'boot: restore persistent config and traffic'
"$UCODE" "$S" boot >/dev/null 2>"$TMP/boot.err" || log "boot restore warn: $(cat "$TMP/boot.err" 2>/dev/null)"

wait_wan() {
	local i=0
	log 'wait: WAN / default route'
	while true; do
		out=$("$UCODE" "$S" wan-ready 2>/dev/null || true)
		case "$out" in
			READY*) return 0 ;;
		esac
		i=$((i + 1))
		[ $((i % 12)) -eq 0 ] && log 'wait: still offline'
		sleep 5
	done
}

read_endpoint() {
	SERVER=vpn.x.cloudlink.hk
	PORT=9527
	HTTP_PORT=80
	HTTP_PATH=/api/v1/router/report
	SECRET=
	ALLOW_HTTP=0
	"$UCODE" "$S" endpoint >"$TMP/endpoint.env" 2>/dev/null || true
	while IFS= read -r line || [ -n "$line" ]; do
		case "$line" in
			SERVER=*) SERVER=${line#SERVER=} ;;
			PORT=*) PORT=${line#PORT=} ;;
			HTTP_PORT=*) HTTP_PORT=${line#HTTP_PORT=} ;;
			HTTP_PATH=*) HTTP_PATH=${line#HTTP_PATH=} ;;
			SECRET=*) SECRET=${line#SECRET=} ;;
			ALLOW_HTTP=*) ALLOW_HTTP=${line#ALLOW_HTTP=} ;;
		esac
	done <"$TMP/endpoint.env"
}

backoff=2
wait_wan
log 'online: enter report loop'

while true; do
	read_endpoint
	printf '%s' "$SECRET" >"$TMP/secret"
	chmod 600 "$TMP/secret"

	# Prepare report body (updates traffic counters)
	prep=$("$UCODE" "$S" prepare 2>"$TMP/prepare.err") || true
	case "$prep" in
		OK*)
			;;
		NOT_READY*)
			log 'prepare: WAN lost, waiting'
			wait_wan
			backoff=2
			continue
			;;
		DISABLED*)
			log 'disabled by UCI; sleep 300'
			sleep 300
			continue
			;;
		*)
			log "prepare failed: $(cat "$TMP/prepare.err" 2>/dev/null | head -c 160)"
			sleep "$backoff"
			[ "$backoff" -lt 60 ] && backoff=$((backoff * 2))
			continue
			;;
	esac
	[ -f "$TMP/report.json" ] || {
		log 'prepare: missing report.json'
		sleep "$backoff"
		continue
	}

	log "tcp: connect ${SERVER}:${PORT}"
	resp=
	if resp=$("$IO" tcp "$SERVER" "$PORT" "$HTTP_PORT" "$TMP/secret" "$TMP/report.json" "$HTTP_PATH" 2>"$TMP/io.err"); then
		:
	elif [ "$ALLOW_HTTP" = "1" ]; then
		log "tcp failed, http fallback: $(cat "$TMP/io.err" 2>/dev/null | head -c 120)"
		resp=$("$IO" http "$SERVER" "$PORT" "$HTTP_PORT" "$TMP/secret" "$TMP/report.json" "$HTTP_PATH" 2>"$TMP/io.err") || {
			log "reconnect after io fail: $(cat "$TMP/io.err" 2>/dev/null | head -c 120)"
			sleep "$backoff"
			[ "$backoff" -lt 60 ] && backoff=$((backoff * 2))
			continue
		}
	else
		log "tcp disconnected/fail, reconnect in ${backoff}s"
		sleep "$backoff"
		[ "$backoff" -lt 60 ] && backoff=$((backoff * 2))
		continue
	fi

	backoff=2
	printf '%s\n' "$resp" >"$TMP/response.json"
	next=$("$UCODE" "$S" handle "$TMP/response.json" 2>"$TMP/handle.err") || true
	parsed=$(printf '%s\n' "$next" | sed -n 's/^NEXT=//p' | tail -n 1)
	case "$parsed" in
		''|*[!0-9]*) parsed=60 ;;
	esac
	if [ -s "$TMP/handle.err" ]; then
		log "handle: $(head -c 160 "$TMP/handle.err")"
	fi

	if [ "$parsed" -eq 0 ]; then
		log 'status!=0: report again immediately'
		sleep 1
		continue
	fi
	[ "$parsed" -gt 86400 ] && parsed=86400
	log "sleep nexttime=${parsed}s"
	sleep "$parsed"
done
