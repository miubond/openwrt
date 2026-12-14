#!/bin/sh
# 将 mp716-config.allow 登记到 keep.d，保配置 sysupgrade 后仍保留刷写门、上传时间、网口校准、可选原厂恢复开关等。
set -e
keep=/lib/upgrade/keep.d/mp716-admin
allow=/lib/upgrade/mp716-config.allow
[ -r "$allow" ] || exit 0
mkdir -p "$(dirname "$keep")"
: >> "$keep"
while IFS= read -r line || [ -n "$line" ]; do
	line=$(echo "$line" | tr -d '\r')
	[ -n "$line" ] || continue
	case "$line" in \#*) continue ;; esac
	p="/$line"
	grep -qxF "$p" "$keep" 2>/dev/null || echo "$p" >> "$keep"
done < "$allow"