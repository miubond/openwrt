#!/usr/bin/env python3
import base64
import os
import sys
from pathlib import Path

import paramiko

HOST = os.environ.get("ROUTER_HOST", "192.168.199.1")
PWD = os.environ.get("ROUTER_SSH_PASSWORD") or os.environ.get("ROUTER_ROOT_PASSWORD")
BASE = Path(__file__).resolve().parents[1] / "integration" / "ram-web"
FILES = [
    ("cloud-report-lib.uc", "/usr/share/mp716/cloud-report-lib.uc", "644"),
    ("cloud-report.uc", "/usr/share/mp716/cloud-report.uc", "644"),
    ("cloud-wg-decrypt.sh", "/usr/share/mp716/cloud-wg-decrypt.sh", "755"),
]


def main() -> int:
    if not PWD:
        print("Set ROUTER_SSH_PASSWORD", file=sys.stderr)
        return 2
    client = paramiko.SSHClient()
    client.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    client.connect(
        HOST, username="root", password=PWD, timeout=20, look_for_keys=False, allow_agent=False
    )

    def run(cmd: str) -> tuple[str, str, int]:
        _, stdout, stderr = client.exec_command(cmd, timeout=120)
        code = stdout.channel.recv_exit_status()
        return stdout.read().decode(), stderr.read().decode(), code

    for name, remote, mode in FILES:
        data = (BASE / name).read_bytes()
        b64 = base64.b64encode(data).decode("ascii")
        # Chunk base64 to stay under argv limits on dropbear
        run(f"rm -f {remote}.b64 {remote}.new")
        step = 60000
        for i in range(0, len(b64), step):
            chunk = b64[i : i + step]
            out, err, code = run(f"printf '%s' '{chunk}' >> {remote}.b64")
            if code != 0:
                print(err or out, file=sys.stderr)
                return code
        out, err, code = run(
            f"base64 -d < {remote}.b64 > {remote}.new && "
            f"mv -f {remote}.new {remote} && chmod {mode} {remote} && "
            f"rm -f {remote}.b64 && wc -c {remote}"
        )
        print(out.strip())
        if code != 0:
            print(err, file=sys.stderr)
            return code

    verify = r"""
set -e
grep -q WGENC1 /usr/share/mp716/cloud-report-lib.uc && echo lib_ok
grep -q decrypt_wg_enc1 /usr/share/mp716/cloud-report.uc && echo report_ok
test -x /usr/share/mp716/cloud-wg-decrypt.sh && echo decrypt_ok
openssl version 2>/dev/null | head -1 || echo no_openssl
/etc/init.d/mp716-cloud-report restart
sleep 1
pgrep -f mp716-cloud-agent >/dev/null && echo agent_running || echo agent_missing
if uci -q get mp716_cloud.main.secret >/dev/null 2>&1; then
  [ -n "$(uci -q get mp716_cloud.main.secret)" ] && echo secret_configured || echo secret_empty
else
  echo secret_empty
fi
"""
    out, err, code = run(verify)
    print(out)
    if err.strip():
        print("stderr:", err.strip())
    client.close()
    return code


if __name__ == "__main__":
    raise SystemExit(main())