"""Install the device Web snapshot and the public test key into an OpenWrt overlay."""

import argparse
import hashlib
import os
import re
import shutil
from datetime import datetime, timezone
from pathlib import Path, PurePosixPath
from zipfile import ZipFile

BUILD_STAMP = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$")
FACTORY_ROOT_HASH = re.compile(r"\$6\$(?:rounds=[0-9]{4,9}\$)?[./0-9A-Za-z]{1,16}\$[./0-9A-Za-z]{86}")


def install_rc_start_link(root: Path, start: int, service: str) -> None:
    """Ship enabled startup links in the image; uci-defaults only handles first-boot repair."""
    init = root / "etc/init.d" / service
    if not init.is_file():
        raise SystemExit(f"Missing init script for rc.d link: {service}")
    rc = root / "etc/rc.d"
    rc.mkdir(parents=True, exist_ok=True)
    link = rc / f"S{start}{service}"
    link.unlink(missing_ok=True)
    relative = PurePosixPath("../init.d") / service
    try:
        link.symlink_to(relative)
    except OSError:
        if os.name != "nt":
            raise
        # Image builds run on Linux; unit tests on Windows may lack symlink privilege.
        shutil.copy2(init, link)
        link.chmod(0o755)


def firmware_build_stamp() -> str:
    raw = os.environ.get("SOURCE_DATE_EPOCH", "").strip()
    if raw:
        try:
            stamp = datetime.fromtimestamp(int(raw), timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        except (OverflowError, OSError, ValueError) as exc:
            raise SystemExit(f"Invalid SOURCE_DATE_EPOCH: {raw}") from exc
    else:
        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    if not BUILD_STAMP.fullmatch(stamp):
        raise SystemExit("Invalid firmware build stamp")
    return stamp


def stage(
    bundle: Path,
    root: Path,
    *,
    web_dist: Path | None = None,
    test_key: bool = True,
    test_public_key: Path | None = None,
    production_public_key: Path | None = None,
    cloud_secret_file: Path | None = None,
) -> None:
    factory_root_hash = os.environ.get("MP716_FACTORY_ROOT_PASSWORD_HASH", "").strip()
    if factory_root_hash and not FACTORY_ROOT_HASH.fullmatch(factory_root_hash):
        raise SystemExit("MP716_FACTORY_ROOT_PASSWORD_HASH must be a SHA-512 crypt hash")
    factory_web_hash = os.environ.get("MP716_FACTORY_WEB_PASSWORD_HASH", "").strip()
    if factory_web_hash and (not factory_root_hash or not FACTORY_ROOT_HASH.fullmatch(factory_web_hash)):
        raise SystemExit("MP716_FACTORY_WEB_PASSWORD_HASH requires a SHA-512 crypt hash and a factory SSH password hash")
    cloud_secret = os.environ.get("MP716_CLOUD_REPORT_SECRET", "").strip()
    secret_path = cloud_secret_file
    if secret_path is None:
        env_secret_file = os.environ.get("MP716_CLOUD_REPORT_SECRET_FILE", "").strip()
        if env_secret_file:
            secret_path = Path(env_secret_file)
    if secret_path is not None:
        cloud_secret = secret_path.read_text(encoding="utf-8").strip()
    if cloud_secret and (len(cloud_secret.encode("utf-8")) > 256 or any(ord(ch) < 32 or ord(ch) == 127 for ch in cloud_secret)):
        raise SystemExit("MP716 cloud report secret must be 1-256 printable bytes without control characters")
    key_destination = "etc/mp716-upgrade/upgrade.pub"
    public_key = None
    if test_public_key is not None or production_public_key is not None:
        key = production_public_key or test_public_key
        public_key = key.read_bytes()
        if len(public_key) != 32:
            raise SystemExit("Expected a 32-byte raw Ed25519 public key")
    if production_public_key is not None and web_dist is None:
        raise SystemExit("Production requires a newly built native Vue distribution")
    paths = {
        "rootfs/www/cgi-bin/mp716": ("www/cgi-bin/mp716", 0o755),
        "rootfs/usr/share/rpcd/acl.d/mp716.json": ("usr/share/rpcd/acl.d/mp716.json", 0o644),
        "rootfs/usr/sbin/mp716-package-verify": ("usr/sbin/mp716-package-verify", 0o755),
    }
    if test_key and public_key is None:
        paths["test-data/upgrade.pub"] = (key_destination, 0o644)
    with ZipFile(bundle) as archive:
        entries = {entry.filename for entry in archive.infolist() if not entry.is_dir()}
        required = paths.keys() if web_dist else paths.keys() | {"rootfs/www/mp716/index.html"}
        if missing := required - entries:
            raise SystemExit("Missing Web inputs: " + ", ".join(sorted(missing)))
        for name in sorted(entries):
            if web_dist is None and name.startswith("rootfs/www/mp716/"):
                path = PurePosixPath(name)
                if ".." in path.parts or "\\" in name:
                    raise SystemExit(f"Invalid Web input path: {name}")
                paths[name] = (str(path.relative_to("rootfs")), 0o644)
        for name, (relative, mode) in paths.items():
            destination = root / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(name) as source, destination.open("wb") as output:
                shutil.copyfileobj(source, output)
            destination.chmod(mode)
    if public_key is not None:
        destination = root / key_destination
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(public_key)
        destination.chmod(0o644)
        if production_public_key is not None:
            destination.with_name("production-release.sha256").write_text(
                hashlib.sha256(public_key).hexdigest() + "\n", encoding="ascii"
            )
    if web_dist is not None:
        if not (web_dist / "index.html").is_file():
            raise SystemExit(f"Missing built Vue frontend: {web_dist}")
        web_root = root / "www/mp716"
        expected = root.resolve() / "www/mp716"
        source = web_dist.resolve()
        if web_root.resolve() != expected or source.is_relative_to(expected) or expected.is_relative_to(source):
            raise SystemExit(f"Unsafe native Web staging path: {web_root}")
        # This directory is wholly owned by the build. A fresh copy removes
        # obsolete chunks when an OpenWrt tree or Image Builder is reused.
        if web_root.exists():
            shutil.rmtree(web_root)
        shutil.copytree(web_dist, web_root)
    # Serve the same entry at both the management IP and /mp716/.
    shutil.copyfile(root / "www/mp716/index.html", root / "www/index.html")
    gateway = root / "usr/share/mp716/httpd.uc"
    gateway.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(Path(__file__).with_name("httpd.uc"), gateway)
    gateway.chmod(0o644)
    cgi = root / "www/cgi-bin/mp716"
    shutil.copyfile(Path(__file__).with_name("cgi-mp716"), cgi)
    cgi.chmod(0o755)
    for name in ("mp716-ucode-compile.sh", "build-meta.uc", "admin.uc", "admin-state.uc", "admin-tick.uc", "apply-task.uc", "network-values.uc", "system-values.uc", "physical-ports.uc", "perf-diag.uc", "dispatch.uc", "capabilities.uc", "native-routes.json", "auth-bootstrap.uc",
                 "system-admin.uc", "system-apply.uc", "diagnostics.uc", "diagnostic-worker.sh",
                 "firewall-admin.uc", "network-services.uc", "network-routes.uc", "network-qos.uc", "port-links.sh",
                 "vpn.uc", "vpn-config.uc", "vpn-runtime.uc", "vpn-render.uc", "vpn-hook.uc", "vpn-services.uc", "vpn-health.uc", "vpn-retired.uc", "vpn-prune.uc", "wireguard.uc", "wg-health.uc", "wg-reconnect.uc",
                 "vpn-ppp-up.sh", "vpn-ppp-down.sh", "vpn-openvpn-up.sh", "vpn-openvpn-down.sh", "timefix.sh", "mp716-uplink.sh",
                 "firmware-job.uc", "firmware-apply.uc", "firmware-verify-task.uc", "firmware-boot-confirm.uc", "factory-recovery.uc", "recovery-supervisor.uc", "upgrade-policy.uc",
                 "mp716-open-production-gate.sh",
                 "cloud-report-lib.uc", "cloud-https.uc", "cloud-wan.uc", "cloud-wg-decrypt.sh", "modem-imei.uc",
                 "cloud-report.uc", "cloud-report-io.sh", "cloud-report-loop.sh", "cloud-factory-reset.sh",
                 "mp716-cloud-bootstrap.sh"):
        shutil.copyfile(Path(__file__).with_name(name), gateway.with_name(name))
        gateway.with_name(name).chmod(0o755 if name.endswith(".sh") else 0o644)
    hotplug_net = root / "etc/hotplug.d/net/40-mp716-uplink"
    hotplug_net.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(Path(__file__).with_name("40-mp716-uplink"), hotplug_net)
    hotplug_net.chmod(0o755)
    cloud_hook = Path(__file__).with_name("95-mp716-cloud-report").read_bytes().replace(b"\r\n", b"\n")
    for event_class in ("iface", "tty", "usbmisc"):
        hook = root / f"etc/hotplug.d/{event_class}/95-mp716-cloud-report"
        hook.parent.mkdir(parents=True, exist_ok=True)
        hook.write_bytes(cloud_hook)
        hook.chmod(0o755)
    uplink_defaults = root / "etc/uci-defaults/99-mp716-uplink-defaults"
    uplink_defaults.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(Path(__file__).with_name("99-mp716-uplink-defaults"), uplink_defaults)
    uplink_defaults.chmod(0o755)
    policy_default = (
        Path(__file__).resolve().parents[1]
        / "openwrt-package"
        / "files"
        / "etc"
        / "mp716-upgrade"
        / "upgrade-policy"
    )
    if policy_default.is_file():
        dest = root / "etc/mp716-upgrade/upgrade-policy"
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(policy_default, dest)
        dest.chmod(0o644)
    uci96 = Path(__file__).with_name("etc-uci-defaults-96-mp716-upgrade-policy")
    if uci96.is_file():
        dst = root / "etc/uci-defaults/96-mp716-upgrade-policy"
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(uci96, dst)
        dst.chmod(0o755)
    vpn_init = root / "etc/init.d/mp716-vpn"
    vpn_init.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(Path(__file__).with_name("mp716-vpn.init"), vpn_init)
    vpn_init.chmod(0o755)
    timefix_init = root / "etc/init.d/mp716-timefix"
    shutil.copyfile(Path(__file__).with_name("mp716-timefix.init"), timefix_init)
    timefix_init.chmod(0o755)
    cloud_init = root / "etc/init.d/mp716-cloud-report"
    shutil.copyfile(Path(__file__).with_name("mp716-cloud-report.init"), cloud_init)
    cloud_init.chmod(0o755)
    cloud_cfg = root / "etc/config/mp716_cloud"
    cloud_cfg.parent.mkdir(parents=True, exist_ok=True)
    cloud_cfg.write_text(
        "config main 'main'\n"
        "\toption enabled '1'\n"
        "\toption report_url 'https://vpn.x.cloudlink.hk/api/v1/router/report'\n"
        "\toption allow_trusted_tcp '0'\n"
        "\toption tcp_command_ack '0'\n"
        "\toption wg_download_host ''\n"
        "\toption secret ''\n"
        "\toption imei ''\n"
        "\toption imei_at_port ''\n"
        "\toption imei_qmi_device ''\n",
        encoding="ascii",
    )
    cloud_cfg.chmod(0o600)
    cloud_state = root / "etc/mp716-cloud"
    cloud_state.mkdir(parents=True, exist_ok=True)
    reset_button = root / "etc/rc.button/reset"
    reset_button.parent.mkdir(parents=True, exist_ok=True)
    reset_button.write_bytes(Path(__file__).with_name("cloud-reset-button").read_bytes().replace(b"\r\n", b"\n"))
    reset_button.chmod(0o755)
    keep = root / "lib/upgrade/keep.d/mp716-admin"
    keep.parent.mkdir(parents=True, exist_ok=True)
    allowlist = Path(__file__).with_name("mp716-config.allow")
    paths = allowlist.read_text(encoding="ascii").splitlines()
    (keep.parent.parent / allowlist.name).write_text("\n".join(paths) + "\n", encoding="ascii")
    keep.write_text("".join(f"/{name}\n" for name in paths), encoding="ascii")
    preinit = root / "lib/preinit/79_mp716_upgrade_config"
    preinit.parent.mkdir(parents=True, exist_ok=True)
    preinit.write_bytes(Path(__file__).with_name(preinit.name).read_bytes().replace(b"\r\n", b"\n"))
    preinit.chmod(0o755)
    sysupgrade = (
        Path(__file__).resolve().parents[1]
        / "openwrt-package"
        / "files"
        / "usr"
        / "sbin"
        / "mp716-sysupgrade"
    )
    if sysupgrade.is_file():
        dest_sysup = root / "usr/sbin/mp716-sysupgrade"
        dest_sysup.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(sysupgrade, dest_sysup)
        dest_sysup.chmod(0o755)
    stock_verify = sysupgrade.with_name("mp716-stock-014-verify")
    if stock_verify.is_file():
        dest_stock = root / "usr/sbin/mp716-stock-014-verify"
        shutil.copyfile(stock_verify, dest_stock)
        dest_stock.chmod(0o755)
    init = root / "etc/init.d/mp716-admin"
    init.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(Path(__file__).with_name("mp716-admin.init"), init)
    init.chmod(0o755)
    share_mp716 = gateway.parent
    for name in ("port-map-chassis-default.json", "mp716-port-map-defaults.sh", "mp716-upgrade-keep-sync.sh"):
        shutil.copyfile(Path(__file__).with_name(name), share_mp716 / name)
        (share_mp716 / name).chmod(0o644 if name.endswith(".json") else 0o755)
    port_maps_src = Path(__file__).with_name("port-maps")
    if port_maps_src.is_dir():
        port_maps_dest = share_mp716 / "port-maps"
        port_maps_dest.mkdir(parents=True, exist_ok=True)
        for item in port_maps_src.glob("*.json"):
            shutil.copyfile(item, port_maps_dest / item.name)
            (port_maps_dest / item.name).chmod(0o644)
    port_map_uci = root / "etc/uci-defaults/94-mp716-port-map-defaults"
    shutil.copyfile(Path(__file__).with_name("94-mp716-port-map-defaults"), port_map_uci)
    port_map_uci.chmod(0o755)
    for source, destination, mode in (
        ("dropbear.config", "etc/config/dropbear", 0o600),
        ("95-mp716-ssh-lan", "etc/uci-defaults/95-mp716-ssh-lan", 0o755),
        ("mp716-wifi-recover.init", "etc/init.d/mp716-wifi-recover", 0o755),
        ("wifi-recover.sh", "usr/share/mp716/wifi-recover.sh", 0o755),
    ):
        path = root / destination
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(Path(__file__).with_name(source).read_bytes().replace(b"\r\n", b"\n"))
        path.chmod(mode)
    wireless_defaults = root / "etc/uci-defaults/97-mp716-wireless-defaults"
    wireless_defaults.write_bytes(Path(__file__).with_name(wireless_defaults.name).read_bytes().replace(b"\r\n", b"\n"))
    wireless_defaults.chmod(0o755)
    migration = Path(__file__).resolve().parents[1] / "migration"
    stock_web_rpcd = root / "usr/share/mp716/mp716-stock-web-rpcd.sh"
    stock_web_rpcd.write_bytes(
        Path(__file__).with_name("mp716-stock-web-rpcd.sh").read_bytes().replace(b"\r\n", b"\n")
    )
    stock_web_rpcd.chmod(0o755)
    migration_flash = gateway.with_name("mp716-migration-production-flash.sh")
    migration_flash.write_bytes(
        (migration / "mp716-migration-production-flash.sh").read_bytes().replace(b"\r\n", b"\n")
    )
    migration_flash.chmod(0o755)
    upgrade_retain = root / "etc/uci-defaults/97-mp716-admin-upgrade-retain"
    upgrade_retain.write_bytes(
        Path(__file__).with_name("97-mp716-admin-upgrade-retain").read_bytes().replace(b"\r\n", b"\n")
    )
    upgrade_retain.chmod(0o755)
    for source, destination, mode in (
        ("99-mp716-stock-014", root / "etc/uci-defaults/98-mp716-014-migration", 0o755),
        ("stock-014-migration.uc", gateway.with_name("stock-014-migration.uc"), 0o644),
        ("stock-014-web.uc", gateway.with_name("stock-014-web.uc"), 0o644),
    ):
        destination.write_bytes((migration / source).read_bytes().replace(b"\r\n", b"\n"))
        destination.chmod(mode)
    factory_hash = root / "etc/mp716-upgrade/factory-root.sha512"
    factory_init = root / "etc/uci-defaults/96-mp716-factory-root"
    if factory_root_hash:
        factory_hash.parent.mkdir(parents=True, exist_ok=True)
        factory_hash.touch(mode=0o600, exist_ok=True)
        factory_hash.chmod(0o600)
        factory_hash.write_text(factory_root_hash + "\n", encoding="ascii")
        factory_init.write_bytes(Path(__file__).with_name(factory_init.name).read_bytes().replace(b"\r\n", b"\n"))
        factory_init.chmod(0o755)
    else:
        factory_hash.unlink(missing_ok=True)
        factory_init.unlink(missing_ok=True)
    factory_web = root / "etc/mp716-upgrade/factory-web.sha512"
    if factory_web_hash:
        factory_web.parent.mkdir(parents=True, exist_ok=True)
        factory_web.touch(mode=0o600, exist_ok=True)
        factory_web.chmod(0o600)
        factory_web.write_text(factory_web_hash + "\n", encoding="ascii")
    else:
        factory_web.unlink(missing_ok=True)
    router_secret = root / "etc/mp716-upgrade/router-report.secret"
    if cloud_secret:
        router_secret.parent.mkdir(parents=True, exist_ok=True)
        router_secret.touch(mode=0o600, exist_ok=True)
        router_secret.chmod(0o600)
        router_secret.write_text(cloud_secret + "\n", encoding="utf-8")
    else:
        router_secret.unlink(missing_ok=True)
    defaults = root / "etc/uci-defaults/98-mp716-admin"
    defaults.parent.mkdir(parents=True, exist_ok=True)
    defaults.write_text(
        "#!/bin/sh\n"
        "/usr/bin/ucode /usr/share/mp716/vpn-prune.uc || exit 1\n"
        "/etc/init.d/mp716-admin enable\n"
        "/etc/init.d/mp716-vpn enable\n"
        "/etc/init.d/mp716-timefix enable\n"
        "/etc/init.d/mp716-wifi-recover enable\n"
        "/etc/init.d/mp716-admin start\n"
        "/etc/init.d/mp716-vpn start\n"
        "/etc/init.d/mp716-timefix start\n"
        "/etc/init.d/mp716-wifi-recover start\n",
        encoding="ascii",
    )
    defaults.chmod(0o755)
    sqm_defaults = root / "etc/uci-defaults/99-mp716-sqm-defaults"
    shutil.copyfile(Path(__file__).with_name("99-mp716-sqm-defaults"), sqm_defaults)
    sqm_defaults.chmod(0o755)
    cloud_defaults = root / "etc/uci-defaults/99-mp716-cloud-report"
    shutil.copyfile(Path(__file__).with_name("99-mp716-cloud-report"), cloud_defaults)
    cloud_defaults.chmod(0o755)
    sysupgrade_init = (
        Path(__file__).resolve().parents[1]
        / "openwrt-package"
        / "files"
        / "etc"
        / "init.d"
        / "mp716-sysupgrade"
    )
    if sysupgrade_init.is_file():
        staged_sysupgrade = root / "etc/init.d/mp716-sysupgrade"
        staged_sysupgrade.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(sysupgrade_init, staged_sysupgrade)
        staged_sysupgrade.chmod(0o755)
    for start, service in (
        (18, "mp716-admin"),
        (59, "mp716-vpn"),
        (98, "mp716-wifi-recover"),
        (95, "mp716-sysupgrade"),
        (99, "mp716-timefix"),
        (99, "mp716-cloud-report"),
    ):
        install_rc_start_link(root, start, service)
    version = Path(__file__).resolve().parents[2].joinpath("config/firmware.version").read_text(encoding="ascii").strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise SystemExit("Invalid firmware build version")
    (root / "etc/mp716-build.version").write_text(version + "\n", encoding="ascii")
    (root / "etc/mp716-build.date").write_text(firmware_build_stamp() + "\n", encoding="ascii")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("root", type=Path)
    parser.add_argument("--web-dist", type=Path)
    key_options = parser.add_mutually_exclusive_group()
    key_options.add_argument("--no-test-key", action="store_true")
    key_options.add_argument("--test-public-key", type=Path)
    key_options.add_argument("--production-public-key", type=Path)
    parser.add_argument("--cloud-secret-file", type=Path)
    args = parser.parse_args()
    stage(
        args.bundle, args.root, web_dist=args.web_dist,
        test_key=not args.no_test_key, test_public_key=args.test_public_key,
        production_public_key=args.production_public_key,
        cloud_secret_file=args.cloud_secret_file,
    )
