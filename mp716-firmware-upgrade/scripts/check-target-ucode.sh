#!/bin/bash
# Compile the deployed entry points with the interpreter and imports in the image.
set -euo pipefail

image_type=$1
extractor=$(realpath -e "$2")
image=$(realpath -e "$3")
project=$(cd "$(dirname "$0")/.." && pwd -P)
emulator=$(command -v qemu-mipsel-static)
sandbox=$(mktemp -d)
trap 'chmod -R u+rwX "$sandbox"; rm -rf -- "$sandbox"' EXIT
root="$sandbox/root"

# Only extract the compiler, its libraries, and the shipped scripts.
# Both root filesystems can contain device nodes that need privileged extraction.
compiler_paths=(lib usr/lib usr/bin/ucode usr/share/mp716)
case "$image_type" in
	initramfs)
		mkdir "$root"
		patterns=()
		for path in "${compiler_paths[@]}"; do
			patterns+=("$path" "$path/*" "./$path" "./$path/*")
		done
		(cd "$root" && "$extractor" -id --no-absolute-filenames "${patterns[@]}" < "$image")
		;;
	sysupgrade)
		"$extractor" -no-progress -d "$root" -offset "$4" "$image" "${compiler_paths[@]}"
		;;
	*)
		echo "Unknown MP716 image type: $image_type" >&2
		exit 2
		;;
esac

# Keep the emulator and bytecode inside the disposable extraction. chroot
# lets the target compiler resolve absolute imports and load its own musl.
install -d -m 755 "$root/mp716-ci"
install -m 755 "$emulator" "$root/mp716-ci/qemu-mipsel-static"
install -d -m 755 "$root/mp716-ci/output"
runner_user="$(id -u):$(id -g)"
entrypoints=(
	httpd admin-tick firmware-boot-confirm firmware-verify-task apply-task system-apply
	vpn-render vpn-prune vpn-hook vpn-health wg-health wg-reconnect stock-014-migration
	cloud-report-lib cloud-https modem-imei cloud-report
)
for entry in "${entrypoints[@]}"; do
	source="/usr/share/mp716/$entry.uc"
	symbol=''
	case "$entry" in
		wg-reconnect) symbol=wg_reconnect_tick ;;
		cloud-report-lib) symbol=build_report ;;
		cloud-https) symbol=telemetry_request ;;
		modem-imei) symbol=read_modem_imei ;;
	esac
	echo "Compile $image_type $source"
	if [ -n "$symbol" ]; then
		# The pinned interpreter compiles exported functions through an import.
		wrapper="/mp716-ci/$entry-module.uc"
		printf "import { %s } from '%s';\n" "$symbol" "$source" > "$root$wrapper"
		source="$wrapper"
	fi
	sudo chroot --userspec="$runner_user" "$root" /mp716-ci/qemu-mipsel-static /usr/bin/ucode \
		-c -s -o "/mp716-ci/output/$entry.ucb" "$source"
	test -s "$root/mp716-ci/output/$entry.ucb"
done
if [ -f "$root/usr/lib/ucode/uclient.so" ]; then
	sudo chroot --userspec="$runner_user" "$root" /mp716-ci/qemu-mipsel-static /usr/bin/ucode \
		-e 'if (!require("uclient")?.new || !require("uloop")?.timer) die("WireGuard downloader modules are unavailable");'
	echo 'WireGuard downloader modules load on target'
fi
install -d -m 1777 "$root/tmp"
for test in auth-bootstrap firmware-job firmware-upload-time recovery-supervisor stock-014-web cloud-report cloud-wan modem-imei qos-wan vpn-profile; do
	install -m 644 "$project/integration/ram-web/tests/$test.uc" "$root/mp716-ci/$test-test.uc"
	sudo chroot --userspec="$runner_user" "$root" /mp716-ci/qemu-mipsel-static /usr/bin/ucode \
		"/mp716-ci/$test-test.uc"
done
install -D -m 644 "$project/integration/ram-web/tests/physical-ports.uc" \
	"$root/usr/share/mp716/tests/physical-ports.uc"
sudo chroot --userspec="$runner_user" "$root" /mp716-ci/qemu-mipsel-static /usr/bin/ucode \
	/usr/share/mp716/tests/physical-ports.uc
# Exercise the apply handler at runtime. The compiler-only root has no upgrade
# executables or Flash devices, so the handler must return the policy rejection.
httpd="$root/usr/share/mp716/httpd.uc"
test "$(grep -Fxc 'main();' "$httpd")" -eq 1
sed 's/^main();$/firmware_v2_apply({ job_id: "invalid-ci-job", keepSettings: true });/' \
	"$httpd" > "$root/mp716-ci/httpd-apply-test.uc"
sudo chroot --userspec="$runner_user" "$root" /mp716-ci/qemu-mipsel-static /usr/bin/ucode \
	/mp716-ci/httpd-apply-test.uc > "$root/mp716-ci/output/httpd-apply-test.txt"
grep -q '^Status: 403 ' "$root/mp716-ci/output/httpd-apply-test.txt"
grep -Eq '"code":[[:space:]]*"FORBIDDEN"' "$root/mp716-ci/output/httpd-apply-test.txt"
echo 'Firmware apply policy guard passed'
echo "ucode compile passed ($image_type, ${#entrypoints[@]} entry points)"
