# Shared helpers for stock 014 Web credentials (sourced by uci-defaults).
# Variables are prefixed because callers keep their own state (and EXIT traps) in plain names.
mp716_valid_web_hash() {
	case "$1" in *'
'*) return 1 ;; esac
	printf '%s\n' "$1" | grep -Eqx '\$1\$[./0-9A-Za-z]{1,8}\$[./0-9A-Za-z]{22}|\$5\$(rounds=[0-9]{4,9}\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{43}|\$6\$(rounds=[0-9]{4,9}\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}'
}

mp716_install_web_login_hash() {
	mp716_web_hash="$1"
	[ -n "$mp716_web_hash" ] || return 1
	mp716_valid_web_hash "$mp716_web_hash" || return 1
	[ "$(uci -q get rpcd.mp716_web)" = login ] && return 2
	uci -q batch <<EOF || return 1
set rpcd.mp716_web=login
set rpcd.mp716_web.username='admin'
set rpcd.mp716_web.password='$mp716_web_hash'
add_list rpcd.mp716_web.read='*'
add_list rpcd.mp716_web.write='*'
commit rpcd
EOF
	chmod 0600 /etc/config/rpcd || return 1
	return 0
}

# After stock 014 migration, SSH root and Web admin must accept the same user password.
mp716_sync_root_login_hash() {
	mp716_root_hash="$1"
	mp716_shadow=/etc/shadow
	mp716_valid_web_hash "$mp716_root_hash" || return 1
	[ -f "$mp716_shadow" ] && [ ! -L "$mp716_shadow" ] || return 1
	umask 077
	mp716_shadow_tmp="$(mktemp /etc/.mp716-sync-root-shadow.XXXXXX)" || return 1
	awk -v hash="$mp716_root_hash" '
		BEGIN { FS = OFS = ":" }
		$1 == "root" {
			roots++
			$2 = hash
			changed = 1
		}
		{ print }
		END { if (roots != 1 || !changed) exit 1 }
	' "$mp716_shadow" > "$mp716_shadow_tmp" || { rm -f "$mp716_shadow_tmp"; return 1; }
	chmod 0600 "$mp716_shadow_tmp" || { rm -f "$mp716_shadow_tmp"; return 1; }
	mv -f "$mp716_shadow_tmp" "$mp716_shadow" || { rm -f "$mp716_shadow_tmp"; return 1; }
}
