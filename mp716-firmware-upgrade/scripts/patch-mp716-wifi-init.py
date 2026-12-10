#!/usr/bin/env python3
"""Patch the OpenWrt mac80211 startup script for the MP716's onboard radio."""

import argparse
from pathlib import Path


PHY_SELECTION = '''// MP716 onboard PHY initialization
const mp716_wmac = '/sys/devices/platform/10300000.wmac';

function mp716_radio0() {
	return ARGV[2] == 'radio0' &&
	       trim(fs.readfile('/tmp/sysinfo/board_name') ?? '') == 'yunxm,mp716';
}

function mp716_onboard(config) {
	return config.path == 'platform/10300000.wmac' && mp716_radio0();
}

function mp716_wait_phy() {
	for (let attempt = 0; attempt < 12; attempt++) {
		let phys = fs.lsdir(mp716_wmac + '/ieee80211') ?? [];
		if (length(phys) == 1 && match(phys[0], /^phy[0-9]+$/) &&
		    match(trim(fs.readfile(mp716_wmac + '/ieee80211/' + phys[0] + '/index') ?? ''), /^[0-9]+$/)) {
			log(`MP716 setup selected ${phys[0]} from the onboard driver after ${attempt} waits`);
			return phys[0];
		}
		if (attempt < 11)
			system('/bin/busybox sleep 1');
	}
	return null;
}

'''


def patch(source: str) -> str:
    replacements = (
        ("function phy_suffix(radio, sep) {", PHY_SELECTION + "function phy_suffix(radio, sep) {"),
        (
            "\tdata.phy = find_phy(data.config, true);\n\tif (!data.phy) {\n"
            "\t\tlog('Bug: PHY is undefined for device');\n\t\tnetifd.set_retry(false);",
            "\tlet onboard = mp716_onboard(data.config);\n"
            "\tdata.phy = onboard ? mp716_wait_phy() : find_phy(data.config, true);\n"
            "\tif (!data.phy) {\n"
            "\t\tif (onboard) {\n"
            "\t\t\tlog('MP716 setup waiting for the onboard PHY to register');\n"
            "\t\t\treturn 1;\n"
            "\t\t}\n"
            "\t\tlog('Bug: PHY is undefined for device');\n\t\tnetifd.set_retry(false);",
        ),
        (
            "\tif (!data.data?.phy) {\n\t\tlog('Bug: PHY is undefined for device');",
            "\tif (!data.data?.phy) {\n"
            "\t\tif (mp716_radio0()) {\n"
            "\t\t\tlog('MP716 teardown skipped before PHY assignment');\n"
            "\t\t\treturn 0;\n"
            "\t\t}\n"
            "\t\tlog('Bug: PHY is undefined for device');",
        ),
        (
            "\tset_default(config, 'rxantenna', 0xffffffff);",
            "\tlet onboard = mp716_onboard(config);\n"
            "\tlet default_antennas = config.txantenna == null && config.rxantenna == null;\n"
            "\tset_default(config, 'rxantenna', 0xffffffff);",
        ),
        (
            "\tif (config.txantenna != data?.txantenna || config.rxantenna != data?.rxantenna)\n"
            "\t\treset_config(phy, config.radio);",
            "\tif ((!onboard || data?.phy || fs.access(`/sys/class/net/${phy}-ap0`)) &&\n"
            "\t    (config.txantenna != data?.txantenna || config.rxantenna != data?.rxantenna))\n"
            "\t\treset_config(phy, config.radio);",
        ),
        (
            "\tsystem(`iw phy ${phy} set antenna ${config.txantenna} ${config.rxantenna}`);",
            "\tif (!onboard || !default_antennas)\n"
            "\t\tsystem(`iw phy ${phy} set antenna ${config.txantenna} ${config.rxantenna}`);",
        ),
    )
    for old, new in replacements:
        if source.count(old) != 1:
            raise ValueError(f"Unsupported mac80211 script near {old.splitlines()[0].strip()}")
        source = source.replace(old, new, 1)
    return source


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    args = parser.parse_args()
    output = patch(args.source.read_text(encoding="utf-8"))
    with args.destination.open("x", encoding="utf-8", newline="\n") as target:
        target.write(output)


if __name__ == "__main__":
    main()
