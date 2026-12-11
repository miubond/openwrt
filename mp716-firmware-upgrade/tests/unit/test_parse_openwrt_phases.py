import importlib.util
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("phases", ROOT / "scripts/parse-openwrt-build-phases.py")
PHASES = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PHASES)


def test_openwrt_time_lines_roll_up_to_phases():
    log = "\n".join([
        "time: tools/cmake/compile#0 1.0 0.5 1.2  90%",
        "time: toolchain/gcc/compile#0 10.0 8.0 12.0  10%",
        "time: target/linux/compile#0 40.0 30.0 45.0  20%",
        "time: package/network/services/dnsmasq/compile#0 2.0 1.0 2.5  80%",
        "time: target/install#0 5.0 4.0 6.0  60%",
    ])
    parsed = PHASES.parse_log(log)
    assert parsed["seconds"]["host_tools"] == 1.2
    assert parsed["seconds"]["toolchain"] == 12.0
    assert parsed["seconds"]["kernel"] == 45.0
    assert parsed["seconds"]["packages"] == 2.5
    assert parsed["seconds"]["image"] == 6.0