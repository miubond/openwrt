"""Push a local file over plink stdin (LF-normalized for --text)."""
import argparse
import subprocess
import sys


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("host")
    ap.add_argument("local")
    ap.add_argument("remote")
    ap.add_argument("--password", default="")
    ap.add_argument("--hostkey", default="")
    ap.add_argument("--mode", default="644")
    ap.add_argument("--text", action="store_true")
    args = ap.parse_args()
    pwd = args.password or __import__("os").environ.get("ROUTER_SSH_PASSWORD", "")
    hk = args.hostkey or __import__("os").environ.get("ROUTER_SSH_HOSTKEY", "")
    if not pwd:
        print("missing password", file=sys.stderr)
        return 2
    data = open(args.local, "rb").read()
    if args.text:
        if data.startswith(b"\xef\xbb\xbf"):
            data = data[3:]
        data = data.replace(b"\r\n", b"\n")
    remote = args.remote.replace("'", "")
    tmp = remote + ".push"
    shell = f"cat > '{tmp}' && chmod {args.mode} '{tmp}' && mv -f '{tmp}' '{remote}'"
    plink = r"C:\Program Files\PuTTY\plink.exe"
    cmd = [plink, "-ssh", f"root@{args.host}", "-pw", pwd]
    if hk:
        cmd += ["-hostkey", hk]
    cmd += ["-batch", shell]
    proc = subprocess.run(cmd, input=data)
    print(f"pushed {len(data)} bytes -> {args.remote} exit={proc.returncode}")
    return proc.returncode


if __name__ == "__main__":
    raise SystemExit(main())