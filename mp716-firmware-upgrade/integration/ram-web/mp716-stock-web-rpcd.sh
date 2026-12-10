# Shared helpers for stock 014 Web credentials (sourced by uci-defaults).
mp716_valid_web_hash() {
	case "$1" in *'
'*) return 1 ;; esac
	printf '%s\n' "$1" | grep -Eqx '\$1\$[./0-9A-Za-z]{1,8}\$[./0-9A-Za-z]{22}|\$5\$(rounds=[0-9]{4,9}\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{43}|\$6\$(rounds=[0-9]{4,9}\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}'
}

mp716_install_web_login_hash() {
	hash="$1"
	[ -n "$hash" ] || return 1
	mp716_valid_web_hash "$hash" || return 1
	[ "$(uci -q get rpcd.mp716_web)" = login ] && return 2
	uci -q batch <<EOF || return 1
set rpcd.mp716_web=login
set rpcd.mp716_web.username='admin'
set rpcd.mp716_web.password='$hash'
add_list rpcd.mp716_web.read='*'
add_list rpcd.mp716_web.write='*'
commit rpcd
EOF
	chmod 0600 /etc/config/rpcd || return 1
	return 0
}

mp716_persist_stock_web_hash() {
	hash="$1"
	file=/etc/mp716-upgrade/migrated-stock-web.hash
	[ -n "$hash" ] || return 1
	mp716_valid_web_hash "$hash" || return 1
	umask 077
	printf '%s\n' "$hash" > "$file" || return 1
	chmod 0600 "$file" || return 1
}

# After stock 014 migration, SSH root and Web admin must accept the same user password.
mp716_sync_root_login_hash() {
	hash="$1"
	shadow=/etc/shadow
	mp716_valid_web_hash "$hash" || return 1
	[ -f "$shadow" ] && [ ! -L "$shadow" ] || return 1
	umask 077
	temporary="$(mktemp /etc/.mp716-sync-root-shadow.XXXXXX)" || return 1
	awk -v hash="$hash" '
		BEGIN { FS = OFS = ":" }
		$1 == "root" {
			roots++
			$2 = hash
			changed = 1
		}
		{ print }
		END { if (roots != 1 || !changed) exit 1 }
	' "$shadow" > "$temporary" || { rm -f "$temporary"; return 1; }
	chmod 0600 "$temporary" || { rm -f "$temporary"; return 1; }
	mv -f "$temporary" "$shadow" || return 1
}