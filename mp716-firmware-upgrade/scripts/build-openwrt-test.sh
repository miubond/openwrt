#!/bin/bash
# Build a TEST image from a dedicated Linux checkout. This script only touches build files.
set -euo pipefail
umask 022

project=$(cd "$(dirname "$0")/.." && pwd -P)
pin=$(cat "$project/config/openwrt.commit")

serial_rx=0
web_input=""
lan_candidate=0
test_public_key=${MP716_TEST_PUBLIC_KEY:-${MP716_RAM_TEST_PUBLIC_KEY:-}}
production_public_key=${MP716_PRODUCTION_PUBLIC_KEY:-}
image_public_key=${production_public_key:-$test_public_key}
if [ -n "$production_public_key" ] && [ -n "$test_public_key" ]; then
	echo "Production and test public keys cannot be mixed." >&2
	exit 2
fi
case "${1:-}" in
	--ram-web|--lan-candidate)
		web_input=$(realpath -e "${2:?Missing Web input}")
		if [ "$1" = --ram-web ]; then
			serial_rx=1
		else
			lan_candidate=1
		fi
		shift 2
		;;
	--serial-rx) serial_rx=1; shift ;;
esac
if [ "$#" -ne 3 ]; then
	echo "usage: bash $0 [--serial-rx | --ram-web WEB_INPUT | --lan-candidate WEB_INPUT] OPENWRT_CHECKOUT DEVICE_PROFILE OUTPUT_DIR" >&2
	exit 2
fi
if [ "$(uname -s)" != Linux ]; then
	echo "Use a Linux build host with a case-sensitive filesystem." >&2
	exit 2
fi
tree=$(cd "$1" && pwd -P)
profile=$(realpath "$2")
mkdir -p "$3"
output=$(cd "$3" && pwd -P)
for path in "$tree" "$project" "$profile"; do
	case "$path" in
		*[[:space:]]*) echo "OpenWrt build paths cannot contain whitespace: $path" >&2; exit 2 ;;
	esac
done
[ -f "$profile" ] || { echo "Missing device profile: $profile" >&2; exit 2; }
python3 - "$project" "$profile" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from packer.manifest import parse_semver

fields = dict(
    line.split("=", 1)
    for line in Path(sys.argv[2]).read_text(encoding="ascii").splitlines()
    if line and not line.startswith("#") and "=" in line
)
if fields.get("product") != "MP716":
    raise SystemExit("The image profile must declare product=MP716")
parse_semver(fields.get("installed_custom_firmware", ""))
PY
[ "$(git -C "$tree" rev-parse HEAD)" = "$pin" ] || {
	echo "Use a dedicated checkout of OpenWrt $pin." >&2
	exit 2
}
[ "$tree" != "$project" ]
cd "$tree"

# The release pins packages in feeds.conf.default. Never follow a moving feed.
packages_pin=093d551675b1119a06ef224d419905e8d6b2af1a
grep -Fxq "src-git packages https://git.openwrt.org/feed/packages.git^$packages_pin" feeds.conf.default
[ ! -e feeds.conf ] || { echo "Custom feed overrides are not allowed." >&2; exit 2; }
if [ "${MP716_USE_PINNED_FEEDS:-0}" = 1 ]; then
	[ "$(git -C feeds/packages rev-parse HEAD)" = "$packages_pin" ] || {
		echo "The offline build requires the pinned packages feed." >&2; exit 2;
	}
	./scripts/feeds update -i packages
else
	./scripts/feeds update packages
fi
[ "$(git -C feeds/packages rev-parse HEAD)" = "$packages_pin" ] || {
	echo "Unexpected packages feed commit." >&2; exit 2;
}
./scripts/feeds install miniupnpd-nftables
if [ -n "$web_input" ]; then
	./scripts/feeds install openvpn-mbedtls sqm-scripts
	install -m 0644 "$project/openwrt-overlay/scripts/mp716-squashfs.py" "$tree/scripts/mp716-squashfs.py"
	python3 "$project/scripts/prepare-native-services.py" "$tree" --without-ipsec
	export MP716_DISABLED_SERVICES=openvpn

	tc_patch=package/network/utils/iproute2/patches/910-mp716-tc-tiny-size.patch
	install -D -m 0644 "$project/openwrt-overlay/$tc_patch" "$tree/$tc_patch"
	xz_patch=tools/squashfs4/patches/910-mp716-xz-contexts.patch
	install -D -m 0644 "$project/openwrt-overlay/$xz_patch" "$tree/$xz_patch"

	dropbear_patch=package/network/services/dropbear/patches/990-mp716-lan-auth.patch
	install -D -m 0644 "$project/openwrt-overlay/$dropbear_patch" "$tree/$dropbear_patch"

	ustream=package/libs/ustream-ssl
	ustream_patch=900-mbedtls-require-peer-verification.patch
	grep -Fxq 'PKG_SOURCE_VERSION:=99f1c0db5a729f615bc5114b3b52fd8ac8083f34' "$ustream/Makefile"
	install -D -m 0644 "$project/openwrt-overlay/$ustream/patches/$ustream_patch" \
		"$ustream/patches/$ustream_patch"
	# Keep the enabling marker with the patched APK, so replacing or reusing the
	# library cannot leave an unrelated overlay advertising strict TLS.
	python3 - "$ustream/Makefile" <<'PY'
from pathlib import Path
import sys

recipe = Path(sys.argv[1])
source = recipe.read_text(encoding="utf-8")
stock = "Package/libustream-mbedtls/install = $(Package/libustream/default/install)\n"
strict = """define Package/libustream-mbedtls/install
\t$(call Package/libustream/default/install,$(1))
\tgrep -aFq MP716_USTREAM_MBEDTLS_STRICT_X509_V1 $(1)/lib/libustream-ssl.so
\t$(INSTALL_DIR) $(1)/usr/share/mp716
\tprintf '%s\\n' MP716_USTREAM_MBEDTLS_STRICT_X509_V1 > $(1)/usr/share/mp716/strict-uclient-tls
endef
"""
if source.count(stock) == 1 and source.count("PKG_RELEASE:=1\n") == 1:
    recipe.write_text(source.replace(stock, strict).replace("PKG_RELEASE:=1\n", "PKG_RELEASE:=2\n"),
                      encoding="utf-8")
elif strict not in source or "PKG_RELEASE:=2\n" not in source:
    raise SystemExit("Unexpected pinned ustream-ssl package recipe")
PY
fi

overlay="$project/openwrt-overlay/target/linux/ramips"
cp "$overlay/dts/mt7628an_yunxm_mp716.dts" target/linux/ramips/dts/
cp "$overlay/image/yunxm_mp716.mk" target/linux/ramips/image/
if [ -n "$web_input" ]; then
	cat "$overlay/dts/mt7628an_yunxm_mp716-lan-test.dtsi" >> target/linux/ramips/dts/mt7628an_yunxm_mp716.dts
	stage_args=()
	if [ -d "$web_input" ]; then
		stage_args+=(--web-dist "$web_input")
		web_input="$project/integration/ram-web/web-input.zip"
	fi
	if [ "$lan_candidate" -eq 1 ] && [ -z "$image_public_key" ]; then
		[ ! -e files/etc/mp716-upgrade/upgrade.pub ] || { echo "Use a checkout without a staged test key." >&2; exit 2; }
		stage_args+=(--no-test-key)
	else
		if [ "$lan_candidate" -eq 0 ]; then
			cat "$project/integration/ram-web/ram-web.dtsi" >> target/linux/ramips/dts/mt7628an_yunxm_mp716.dts
		fi
		if [ -n "$production_public_key" ]; then
			stage_args+=(--production-public-key "$production_public_key")
		elif [ -n "$test_public_key" ]; then
			stage_args+=(--test-public-key "$test_public_key")
		fi
	fi
	python3 "$project/integration/ram-web/stage.py" "$web_input" "$tree/files" "${stage_args[@]}"
	install -D -m 0755 "$project/integration/ram-web/03_mp716_ram_web" files/etc/board.d/03_mp716_ram_web
	if [ "$lan_candidate" -eq 1 ]; then
		bash "$project/scripts/write-release-upgrade-policy-overlay.sh" "$tree/files"
	fi
fi
include='include ./yunxm_mp716.mk'
grep -Fxq "$include" target/linux/ramips/image/mt76x8.mk ||
	printf '\n%s\n' "$include" >> target/linux/ramips/image/mt76x8.mk

package="$tree/package/mp716-sysupgrade"
mkdir -p "$package"
cp -R "$project/integration/openwrt-package/." "$package/"
sed -i 's/\r$//' "$package/Makefile" "$package/files/usr/sbin/mp716-sysupgrade" \
	"$package/files/etc/init.d/mp716-sysupgrade"
export MP716_SOURCE_DIR="$project"
export MP716_IMAGE_PROFILE="$profile"

# Build the MP716-specific onboard-PHY fix into wifi-scripts. An exported
# Image Builder then carries the same wifi-scripts package as the full build.
mac80211_source=package/network/config/wifi-scripts/files-ucode/lib/netifd/wireless/mac80211.sh
if ! grep -Fq '// MP716 onboard PHY initialization' "$mac80211_source"; then
	python3 "$project/scripts/patch-mp716-wifi-init.py" "$mac80211_source" "$mac80211_source.mp716"
	chmod --reference="$mac80211_source" "$mac80211_source.mp716"
	mv "$mac80211_source.mp716" "$mac80211_source"
fi

cat > .config <<'CONFIG'
CONFIG_DEVEL=y
CONFIG_BROKEN=y
CONFIG_TARGET_ramips=y
CONFIG_TARGET_ramips_mt76x8=y
CONFIG_TARGET_ramips_mt76x8_DEVICE_yunxm_mp716=y
CONFIG_PACKAGE_mp716-sysupgrade=y
CONFIG
if [ -n "${MP716_CCACHE_DIR:-}" ]; then
	mkdir -p "$MP716_CCACHE_DIR"
	printf 'CONFIG_CCACHE=y\nCONFIG_CCACHE_DIR="%s"\n' "$MP716_CCACHE_DIR" >> .config
	export CCACHE_STATSLOG="$output/ccache-stats.log"
	: > "$CCACHE_STATSLOG"
fi
if [ "$lan_candidate" -eq 0 ]; then
	echo CONFIG_TARGET_ROOTFS_INITRAMFS=y >> .config
else
	echo '# CONFIG_TARGET_ROOTFS_INITRAMFS is not set' >> .config
	if [ "${MP716_EXPORT_IMAGEBUILDER:-0}" = 1 ]; then
		printf '%s\n' CONFIG_IB=y CONFIG_IB_STANDALONE=y >> .config
	fi
fi
if [ "$serial_rx" -eq 1 ]; then
	cat >> .config <<'CONFIG'
# CONFIG_TARGET_ROOTFS_SQUASHFS is not set
CONFIG_BUSYBOX_CUSTOM=y
CONFIG_BUSYBOX_CONFIG_RX=y
CONFIG
else
	printf '%s\n' CONFIG_TARGET_ROOTFS_SQUASHFS=y CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=256 >> .config
fi
if [ -n "$web_input" ]; then
	cat >> .config <<'CONFIG'
CONFIG_PACKAGE_uhttpd=y
CONFIG_PACKAGE_rpcd=y
# Keep system debugfs and mesh. The native UI reads wireless status via nl80211/ubus.
CONFIG_KERNEL_DEBUG_FS=y
CONFIG_PACKAGE_MAC80211_MESH=y
# CONFIG_PACKAGE_MAC80211_DEBUGFS is not set
CONFIG_PACKAGE_ucode=y
CONFIG_PACKAGE_ucode-mod-fs=y
CONFIG_PACKAGE_ucode-mod-ubus=y
CONFIG_PACKAGE_ucode-mod-uci=y
CONFIG_PACKAGE_ucode-mod-uclient=y
CONFIG_PACKAGE_ucode-mod-uloop=y
CONFIG_PACKAGE_libustream-mbedtls=y
CONFIG_BUSYBOX_CUSTOM=y
CONFIG_BUSYBOX_CONFIG_SETSID=y
CONFIG_BUSYBOX_CONFIG_TIMEOUT=y
CONFIG_BUSYBOX_CONFIG_PING=y
CONFIG_BUSYBOX_CONFIG_FEATURE_FANCY_PING=y
CONFIG_BUSYBOX_CONFIG_TRACEROUTE=y
CONFIG_BUSYBOX_CONFIG_NSLOOKUP=y
CONFIG_BUSYBOX_CONFIG_NC=y
CONFIG_BUSYBOX_CONFIG_BASE64=y
CONFIG_BUSYBOX_CONFIG_CRYPTPW=y
CONFIG_PACKAGE_ppp=y
CONFIG_PACKAGE_ppp-mod-pppoe=y
CONFIG_PACKAGE_openvpn-mbedtls=y
CONFIG_PACKAGE_kmod-wireguard=y
CONFIG_PACKAGE_wireguard-tools=y
CONFIG_PACKAGE_ca-bundle=y
CONFIG_PACKAGE_resolveip=y
CONFIG_PACKAGE_sqm-scripts=y
CONFIG_PACKAGE_kmod-sched-cake=y
CONFIG_PACKAGE_kmod-usb2=y
CONFIG_PACKAGE_kmod-usb-ohci=y
CONFIG_PACKAGE_kmod-usb-net=y
CONFIG_PACKAGE_kmod-usb-net-cdc-ether=y
CONFIG_PACKAGE_kmod-usb-net-rndis=y
CONFIG_PACKAGE_kmod-usb-net-asix=y
CONFIG_PACKAGE_kmod-usb-net-rtl8152=y
CONFIG_PACKAGE_uqmi=y
CONFIG_PACKAGE_kmod-usb-net-qmi-wwan=y
CONFIG_PACKAGE_kmod-usb-serial-option=y
CONFIG_PACKAGE_kmod-usb-acm=y
CONFIG

fi
make defconfig 2>&1 | tee "$output/defconfig.log"
# Preserve the resolved configuration even if a required dependency was dropped.
cp .config "$output/openwrt.config"
required_config=(CONFIG_TARGET_ramips_mt76x8_DEVICE_yunxm_mp716 CONFIG_PACKAGE_mp716-sysupgrade
	CONFIG_PACKAGE_kmod-mt7603 CONFIG_PACKAGE_wpad-basic-mbedtls
	CONFIG_PACKAGE_firewall4 CONFIG_PACKAGE_miniupnpd-nftables CONFIG_PACKAGE_swconfig
	CONFIG_PACKAGE_dnsmasq)
if [ -n "${MP716_CCACHE_DIR:-}" ]; then
	required_config+=(CONFIG_CCACHE)
fi
if [ "$lan_candidate" -eq 1 ] && [ "${MP716_EXPORT_IMAGEBUILDER:-0}" = 1 ]; then
	required_config+=(CONFIG_IB CONFIG_IB_STANDALONE)
fi
if [ "$lan_candidate" -eq 0 ]; then
	required_config+=(CONFIG_TARGET_ROOTFS_INITRAMFS)
elif ! grep -Fxq '# CONFIG_TARGET_ROOTFS_INITRAMFS is not set' .config; then
	echo "LAN candidate requires initramfs to be disabled after make defconfig." >&2
	exit 2
fi
if [ "$serial_rx" -eq 1 ]; then
	required_config+=(CONFIG_BUSYBOX_CUSTOM CONFIG_BUSYBOX_CONFIG_RX)
	grep -Fxq '# CONFIG_TARGET_ROOTFS_SQUASHFS is not set' .config
else
	required_config+=(CONFIG_TARGET_ROOTFS_SQUASHFS)
	grep -Fxq CONFIG_TARGET_SQUASHFS_BLOCK_SIZE=256 .config
fi
if [ -n "$web_input" ]; then
	grep -Fxq '# CONFIG_PACKAGE_MAC80211_DEBUGFS is not set' .config || {
		echo 'Native image unexpectedly enables mac80211 debugfs' >&2; exit 2;
	}
	required_config+=(CONFIG_KERNEL_DEBUG_FS CONFIG_PACKAGE_MAC80211_MESH)
	required_config+=(CONFIG_PACKAGE_uhttpd CONFIG_PACKAGE_rpcd CONFIG_PACKAGE_ucode
		CONFIG_PACKAGE_ucode-mod-fs CONFIG_PACKAGE_ucode-mod-ubus CONFIG_PACKAGE_ucode-mod-uci
		CONFIG_PACKAGE_ucode-mod-uclient CONFIG_PACKAGE_ucode-mod-uloop CONFIG_PACKAGE_libustream-mbedtls
		CONFIG_BUSYBOX_CONFIG_SETSID CONFIG_BUSYBOX_CONFIG_TIMEOUT CONFIG_BUSYBOX_CONFIG_TRACEROUTE
		CONFIG_BUSYBOX_CONFIG_PING CONFIG_BUSYBOX_CONFIG_FEATURE_FANCY_PING CONFIG_BUSYBOX_CONFIG_NSLOOKUP
		CONFIG_BUSYBOX_CONFIG_NC CONFIG_BUSYBOX_CONFIG_BASE64 CONFIG_BUSYBOX_CONFIG_CRYPTPW
		CONFIG_PACKAGE_ppp CONFIG_PACKAGE_ppp-mod-pppoe CONFIG_PACKAGE_openvpn-mbedtls
		CONFIG_PACKAGE_kmod-ppp CONFIG_PACKAGE_kmod-pppoe CONFIG_PACKAGE_kmod-tun
		CONFIG_PACKAGE_kmod-wireguard CONFIG_PACKAGE_wireguard-tools
		CONFIG_PACKAGE_ca-bundle CONFIG_PACKAGE_resolveip CONFIG_PACKAGE_sqm-scripts CONFIG_PACKAGE_kmod-sched-cake
		CONFIG_PACKAGE_kmod-usb2 CONFIG_PACKAGE_kmod-usb-ohci
		CONFIG_PACKAGE_kmod-usb-net CONFIG_PACKAGE_kmod-usb-net-cdc-ether
		CONFIG_PACKAGE_kmod-usb-net-rndis CONFIG_PACKAGE_kmod-usb-net-asix
		CONFIG_PACKAGE_kmod-usb-net-rtl8152
		CONFIG_PACKAGE_uqmi CONFIG_PACKAGE_wwan
		CONFIG_PACKAGE_kmod-usb-net-qmi-wwan CONFIG_PACKAGE_kmod-usb-wdm
		CONFIG_PACKAGE_kmod-usb-serial-option CONFIG_PACKAGE_kmod-usb-serial-wwan
		CONFIG_PACKAGE_kmod-usb-serial CONFIG_PACKAGE_kmod-usb-acm)
fi
for required in "${required_config[@]}"; do
	grep -Fxq "$required=y" .config || { echo "Missing build configuration: $required" >&2; exit 2; }
done

jobs=${JOBS:-2}
make -j"$jobs" download V=s 2>&1 | tee "$output/download.log"
make -j"$jobs" V=s 2>&1 | tee "$output/build.log"
if [ -n "${MP716_CCACHE_DIR:-}" ]; then
	if ! CCACHE_DIR="$MP716_CCACHE_DIR" staging_dir/host/bin/ccache --show-log-stats > "$output/ccache.log"; then
		echo 'Unable to report OpenWrt compiler cache statistics' >&2
	fi
fi

target=bin/targets/ramips/mt76x8
shopt -s nullglob
sysupgrade=("$target"/*-yunxm_mp716-squashfs-sysupgrade.bin)
initramfs=("$target"/*-yunxm_mp716-initramfs-kernel.bin)
wireless_entries=(usr/sbin/wpad lib/firmware/mt7628_e1.bin lib/firmware/mt7628_e2.bin)
network_entries=(sbin/swconfig sbin/fw4 usr/sbin/nft usr/sbin/dnsmasq
	usr/sbin/miniupnpd etc/init.d/miniupnpd etc/config/firewall etc/config/upnpd)
source "$project/scripts/check-native-rootfs.sh"
export_wireguard_ram_bundle() {
	local roots=(build_dir/target-*/root-ramips) linux_dirs root kver stage
	[ "${#roots[@]}" -eq 1 ] || { echo "Missing target rootfs staging directory." >&2; return 2; }
	root=${roots[0]}
	kver=$(basename "$root"/lib/modules/*)
	stage="$output/wireguard-ram"
	rm -rf "$stage" && mkdir -p "$stage/modules"
	cp "$root/usr/bin/wg" "$root/lib/netifd/proto/wireguard.sh" "$stage/"
	find "$root/lib/modules/$kver" -maxdepth 1 -type f \
		\( -name 'wireguard.ko' -o -name '*curve25519*.ko' -o -name '*chacha*.ko' -o -name '*poly1305*.ko' \
		-o -name 'udp_tunnel.ko' -o -name 'ip6_udp_tunnel.ko' -o -name '*blake2s*.ko' \) -exec cp {} "$stage/modules/" \;
	[ -f "$stage/modules/wireguard.ko" ] || { echo "Missing wireguard.ko in target rootfs." >&2; return 2; }
	linux_dirs=(build_dir/target-*/linux-ramips_mt76x8/linux-*/)
	{
		echo "kernel=$kver"
		echo "vermagic=$(grep -ao 'vermagic=[^[:cntrl:]]*' "$stage/modules/wireguard.ko" | head -n1 | cut -d= -f2-)"
		echo "builtin_config_sha256=$(grep -E '^CONFIG_[A-Z0-9_]+=y$' "${linux_dirs[0]}.config" | LC_ALL=C sort | sha256sum | cut -d' ' -f1)"
	} > "$stage/manifest"
	grep -E '^CONFIG_[A-Z0-9_]+=y$' "${linux_dirs[0]}.config" | LC_ALL=C sort > "$stage/kernel-builtin.config"
	tar -C "$output" -czf "$output/wireguard-ram-$kver.tgz" wireguard-ram
	rm -rf "$stage"
}
export_wireguard_ram_bundle
if [ -n "$web_input" ]; then
	compilers=(build_dir/target-*/linux-ramips_mt76x8/linux-*/scripts/dtc/dtc)
	[ "${#compilers[@]}" -eq 1 ] || { echo "Missing kernel device tree compiler." >&2; exit 2; }
	linux_dir=${compilers[0]%/scripts/dtc/dtc}
	"${compilers[0]}" -q -I dtb -O dts \
		"$linux_dir/../image-mt7628an_yunxm_mp716.dtb" > "$output/board.dts"
	python3 "$project/scripts/check-test-dts.py" "$output/board.dts" "$lan_candidate"
fi
if [ "$serial_rx" -eq 1 ]; then
	[ "${#initramfs[@]}" -eq 1 ] && [ "${#sysupgrade[@]}" -eq 0 ] || {
		echo "Expected only the MP716 initramfs image." >&2
		exit 2
	}
	archives=(build_dir/target-*/linux-ramips_mt76x8/linux-*/usr/initramfs_data.cpio)
	[ "${#archives[@]}" -eq 1 ] || { echo "Missing MP716 initramfs CPIO archive." >&2; exit 2; }
	staging_dir/host/bin/cpio -it < "${archives[0]}" > "$output/initramfs-files.txt"
	entries=(usr/bin/rx sbin/sysupgrade usr/libexec/validate_firmware_image "${wireless_entries[@]}" "${network_entries[@]}")
	grep -Eq '^(\./)?lib/modules/[^/]+/mt7603e\.ko(\.(xz|zst|gz))?$' "$output/initramfs-files.txt"
	name=openwrt-ramips-mt76x8-yunxm_mp716-initramfs-rx-kernel.bin
	if [ -n "$web_input" ]; then
		entries+=(etc/mp716-upgrade/upgrade.pub usr/share/mp716/strict-uclient-tls)
		name=openwrt-ramips-mt76x8-yunxm_mp716-initramfs-ram-web-kernel.bin
	fi
	for entry in "${entries[@]}"; do
		grep -Eq "^(\\./)?$entry$" "$output/initramfs-files.txt" || {
			echo "Missing initramfs entry: $entry" >&2
			exit 2
		}
	done
	if [ -n "$web_input" ]; then
		# CPIO implementations may prefix relative entries with ./.
		sed 's@^\./@@' "$output/initramfs-files.txt" > "$output/native-rootfs-files.txt"
		check_native_rootfs "$output/native-rootfs-files.txt" ''
		staging_dir/host/bin/cpio -itv < "${archives[0]}" > "$output/native-rootfs-modes.txt"
		check_native_rootfs_access "$output/native-rootfs-modes.txt" ''
		if [ "${MP716_REQUIRE_UCODE_COMPILE:-0}" = 1 ]; then
			bash "$project/scripts/check-target-ucode.sh" initramfs staging_dir/host/bin/cpio "${archives[0]}" \
				2>&1 | tee "$output/ucode-compile.log"
		fi
	fi
	if [ -n "$web_input" ] && [ -n "$image_public_key" ]; then
		staging_dir/host/bin/cpio -i --to-stdout 'etc/mp716-upgrade/upgrade.pub' './etc/mp716-upgrade/upgrade.pub' \
			< "${archives[0]}" > "$output/ram-upgrade.pub"
		if ! cmp -s "$image_public_key" "$output/ram-upgrade.pub"; then
			echo "The compiled RAM image has the wrong upgrade public key." >&2
			exit 2
		fi
	fi
	cp "${initramfs[0]}" "$output/$name"
	cp .config "$output/openwrt.config"
	(cd "$output" && sha256sum "$name" > SHA256SUMS)
	python3 "$project/scripts/record-test-build.py" "$output" "$pin" initramfs
	exit 0
fi
[ "${#sysupgrade[@]}" -eq 1 ] && [ "${#initramfs[@]}" -eq "$((1 - lan_candidate))" ] || {
	echo "Unexpected set of MP716 target images." >&2
	exit 2
}
[ "$(wc -c < "${sysupgrade[0]}")" -le 8060928 ] || {
	echo "Final sysupgrade image exceeds the firmware partition." >&2
	exit 2
}
python3 "$project/scripts/check-production-image-budget.py" "${sysupgrade[0]}"
metadata="$output/sysupgrade-metadata.json"
staging_dir/host/bin/fwtool -i "$metadata" "${sysupgrade[0]}"
offset=$(python3 - "$project" "$metadata" "${sysupgrade[0]}" <<'PY'
import json
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from packer.image_format import inspect_payload

with open(sys.argv[2], encoding="utf-8") as stream:
    metadata = json.load(stream)
if "yunxm,mp716" not in metadata.get("supported_devices", []):
    raise SystemExit("MP716 is missing from sysupgrade metadata")
print(inspect_payload(Path(sys.argv[3]).read_bytes()).squashfs_offset)
PY
)
unsquashfs=staging_dir/host/bin/unsquashfs4
"$unsquashfs" -offset "$offset" -cat "${sysupgrade[0]}" etc/mp716-upgrade/device.profile |
	cmp - "$profile"
for gate in flash-gate:closed platform:unconfirmed; do
	"$unsquashfs" -offset "$offset" -cat "${sysupgrade[0]}" "etc/mp716-upgrade/${gate%:*}" |
		grep -Fxq "${gate#*:}"
done
"$unsquashfs" -offset "$offset" -ls "${sysupgrade[0]}" > "$output/rootfs-files.txt"
entries=(usr/sbin/mp716-upgraded usr/sbin/mp716-sysupgrade etc/rc.d/S95mp716-sysupgrade "${wireless_entries[@]}" "${network_entries[@]}")
grep -Eq '^squashfs-root/lib/modules/[^/]+/mt7603e\.ko(\.(xz|zst|gz))?$' "$output/rootfs-files.txt"
if [ "$lan_candidate" -eq 1 ]; then
	entries+=(usr/share/mp716/strict-uclient-tls)
	check_native_rootfs "$output/rootfs-files.txt" 'squashfs-root/'
	"$unsquashfs" -offset "$offset" -ll "${sysupgrade[0]}" > "$output/native-rootfs-modes.txt"
	check_native_rootfs_access "$output/native-rootfs-modes.txt" 'squashfs-root/'
	if [ -n "${MP716_WEB_RELEASE_REPORT:-}" ]; then
		python3 "$project/scripts/verify-joint-image.py" "${sysupgrade[0]}" "$unsquashfs" \
			--web-report "$MP716_WEB_RELEASE_REPORT" --staged-root "$tree/files" \
			--report "$output/joint-image.json"
	fi
	if [ "${MP716_REQUIRE_UCODE_COMPILE:-0}" = 1 ]; then
		bash "$project/scripts/check-target-ucode.sh" sysupgrade "$unsquashfs" "${sysupgrade[0]}" "$offset" \
			2>&1 | tee "$output/ucode-compile.log"
	fi
	if [ -n "$image_public_key" ]; then
		entries+=(etc/mp716-upgrade/upgrade.pub)
		"$unsquashfs" -offset "$offset" -cat "${sysupgrade[0]}" etc/mp716-upgrade/upgrade.pub > "$output/sysupgrade-upgrade.pub"
		cmp "$image_public_key" "$output/sysupgrade-upgrade.pub"
	elif grep -Fxq 'squashfs-root/etc/mp716-upgrade/upgrade.pub' "$output/rootfs-files.txt"; then
		echo "Unexpected test public key in the sysupgrade candidate." >&2
		exit 2
	fi
fi
for entry in "${entries[@]}"; do
	grep -Fxq "squashfs-root/$entry" "$output/rootfs-files.txt"
done
images=("${sysupgrade[@]}" "${initramfs[@]}")
cp "${images[@]}" "$output/"
cp .config "$output/openwrt.config"
names=("${images[@]##*/}")
(cd "$output" && sha256sum "${names[@]}" > SHA256SUMS)
python3 "$project/scripts/record-test-build.py" "$output" "$pin" sysupgrade
if [ "$lan_candidate" -eq 1 ] && [ "${MP716_EXPORT_IMAGEBUILDER:-0}" = 1 ]; then
	builders=("$target"/*-imagebuilder-*.tar.zst)
	[ "${#builders[@]}" -eq 1 ] || { echo "Missing standalone MP716 Image Builder." >&2; exit 2; }
	python3 "$project/scripts/imagebuilder-pin.py" create "${builders[0]}" .config "$output/imagebuilder"
fi
