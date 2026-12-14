#!/bin/sh
# 缺省外壳网口标注（恢复出厂后 overlay 丢失时重装）。幂等。
. /lib/functions.sh
[ "$(board_name)" = yunxm,mp716 ] || exit 0
tpl=/usr/share/mp716/port-map-chassis-default.json
[ -r "$tpl" ] || exit 0
mac=$(jsonfilter -i /etc/board.json -e '@.network.lan.macaddr' 2>/dev/null) || exit 0
case "$mac" in
	""|00:00:00:00:00:00|ff:ff:ff:ff:ff:ff) exit 0 ;;
esac
mac_key=$(echo "$mac" | tr 'A-Z' 'a-z' | tr -d ':')
dest=/etc/mp716-admin/port-map.json
per_dev=/usr/share/mp716/port-maps/${mac_key}.json

install_tpl() {
	mkdir -p /etc/mp716-admin
	sed "s/__LAN_MAC__/$mac/g" "$tpl" > "$dest"
	chmod 600 "$dest"
}

if [ -r "$per_dev" ]; then
	mkdir -p /etc/mp716-admin
	cp "$per_dev" "$dest"
	chmod 600 "$dest"
	exit 0
fi

if [ -f "$dest" ]; then
	# 修正旧版线性默认（P0=LAN1）：实机 P0=LAN4…P3=LAN1。
	sp=$(jsonfilter -i "$dest" -e '@.mappings[0].switch_port' 2>/dev/null)
	label=$(jsonfilter -i "$dest" -e '@.mappings[0].label' 2>/dev/null)
	if [ "$sp" = "0" ] && [ "$label" = "LAN1" ]; then
		install_tpl
	fi
	exit 0
fi

install_tpl
exit 0