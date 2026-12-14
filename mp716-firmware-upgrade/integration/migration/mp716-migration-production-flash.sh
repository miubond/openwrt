#!/bin/sh
# 原厂 014 保配置迁到自研后的默认刷写门（production + operator-approved）。
# 量产镜像出厂仍为 closed；仅在实际完成 stock-014 迁移后调用。
set -e

mp716_migration_open_production_flash() {
	dir=/etc/mp716-upgrade
	pub="$dir/upgrade.pub"
	mkdir -p "$dir"
	printf '%s\n' production > "$dir/upgrade-policy"
	printf '%s\n' operator-waived > "$dir/recovery-policy"
	printf '%s\n' operator-approved > "$dir/flash-gate"
	printf '%s\n' confirmed > "$dir/platform"
	if [ ! -f "$pub" ] || [ "$(wc -c < "$pub")" -ne 32 ]; then
		echo 'MP716: skip migration flash gate (missing upgrade.pub)' >&2
		return 1
	fi
	sha256sum "$pub" | awk '{print $1}' > "$dir/production-release.sha256"
	chmod 644 "$dir/upgrade-policy" "$dir/flash-gate" "$dir/platform" \
		"$dir/recovery-policy" "$dir/production-release.sha256"
	rm -f /etc/mp716/allow-flash-upgrade
	if [ -x /usr/share/mp716/mp716-upgrade-keep-sync.sh ]; then
		/usr/share/mp716/mp716-upgrade-keep-sync.sh || true
	else
		keep=/lib/upgrade/keep.d/mp716-admin
		for p in \
			/etc/mp716-upgrade/flash-gate \
			/etc/mp716-upgrade/platform \
			/etc/mp716-upgrade/upgrade-policy \
			/etc/mp716-upgrade/recovery-policy \
			/etc/mp716-upgrade/production-release.sha256
		do
			grep -qxF "$p" "$keep" 2>/dev/null || echo "$p" >> "$keep"
		done
	fi
	printf 'MP716: production flash gate enabled after stock-014 migration\n'
}