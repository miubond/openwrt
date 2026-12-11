#!/bin/sh
# 原厂 014：在已有 Telnet root 会话内，用 /tmp 中的 dropbearmulti 临时监听 LAN:22。
# 用法（路由器上）：
#   LAN_IP=192.168.199.1 DROPBEAR_SRC=/path/to/dropbearmulti sh stock-014-temp-lan-ssh.sh
# DROPBEAR_SRC 可为从 OpenWrt mipsel 构建产物、或部分 014 上的 /etc/ssh-local/dropbearmulti。
set -eu

LAN_IP="${LAN_IP:-192.168.199.1}"
DROPBEAR_SRC="${DROPBEAR_SRC:?set DROPBEAR_SRC to audited dropbearmulti}"
TAG="${TAG:-mp716-ssh-test-$(date +%s)}"
WORKDIR="/tmp/${TAG}"

mkdir -p "$WORKDIR"
umask 077
cp -f "$DROPBEAR_SRC" "$WORKDIR/dropbearmulti"
chmod 0700 "$WORKDIR/dropbearmulti"

cat >"$WORKDIR/cleanup.sh" <<EOF
#!/bin/sh
if [ -r "$WORKDIR/listener.pid" ]; then
	pid=\$(cat "$WORKDIR/listener.pid")
	case "\$pid" in
		''|*[!0-9]*|0|1) exit 1;;
	esac
	if [ "\$(readlink /proc/\$pid/exe 2>/dev/null)" = $WORKDIR/dropbearmulti ]; then
		kill -TERM "\$pid" 2>/dev/null || true
		sleep 1
		if [ "\$(readlink /proc/\$pid/exe 2>/dev/null)" = $WORKDIR/dropbearmulti ]; then
			kill -KILL "\$pid" 2>/dev/null || true
		fi
	fi
fi
rm -rf "$WORKDIR"
EOF
chmod 0700 "$WORKDIR/cleanup.sh"

cat >"$WORKDIR/supervisor.sh" <<EOF
#!/bin/sh
umask 077
cleanup() {
	trap - EXIT HUP INT TERM
	/bin/sh "$WORKDIR/cleanup.sh"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
(
	trap - EXIT
	trap '' HUP
	: > "$WORKDIR/watchdog.ready" || exit 1
	ticks=0
	while [ -d "$WORKDIR" ] && [ "\$ticks" -lt 450 ]; do
		sleep 2
		ticks=\$((ticks + 1))
	done
	[ ! -d "$WORKDIR" ] || /bin/sh "$WORKDIR/cleanup.sh"
) </dev/null >/dev/null 2>&1 &
watchdog=\$!
for tick in 1 2 3 4 5; do
	[ -f "$WORKDIR/watchdog.ready" ] && break
	sleep 1
done
[ -f "$WORKDIR/watchdog.ready" ] && kill -0 "\$watchdog" || exit 1
"$WORKDIR/dropbearmulti" dropbearkey -t ed25519 -f "$WORKDIR/ssh_host_ed25519_key" || exit 1
"$WORKDIR/dropbearmulti" dropbearkey -y -f "$WORKDIR/ssh_host_ed25519_key" > "$WORKDIR/public.txt" || exit 1
(
	while [ -d "$WORKDIR" ] && [ ! -f "$WORKDIR/listener.ready" ]; do sleep 1; done
	[ -f "$WORKDIR/listener.ready" ] || exit 1
	exec "$WORKDIR/dropbearmulti" dropbear -F -E -j -k -r "$WORKDIR/ssh_host_ed25519_key" -l br-lan -p ${LAN_IP}:22
) </dev/null &
listener=\$!
printf '%s\\n' "\$listener" > "$WORKDIR/listener.pid" || { kill "\$listener"; exit 1; }
: > "$WORKDIR/listener.ready" || { kill "\$listener"; exit 1; }
wait "\$listener"
EOF
chmod 0700 "$WORKDIR/supervisor.sh"

echo "WORKDIR=$WORKDIR"
echo "Run: /bin/sh $WORKDIR/supervisor.sh &"
echo "Then on PC read host key from router: cat $WORKDIR/public.txt"
echo "Cleanup: /bin/sh $WORKDIR/cleanup.sh"