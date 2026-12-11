#!/usr/bin/env python3
"""Regenerate config/native-web-vpn.patch from the pinned web/ snapshot."""

from __future__ import annotations

import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

PROJECT = Path(__file__).resolve().parents[1]
WEB = PROJECT / "web"
PATCH = PROJECT / "config/native-web-vpn.patch"
PROFILE = (
    "src/nav.ts",
    "src/router/index.ts",
    "src/nav.spec.ts",
    "native-web-contract.json",
)

LEGACY_GET = {
    "GET vpn/online",
    "GET vpn/pptp",
    "GET vpn/pptpd",
    "GET vpn/users",
    "GET vpn/xl2tp",
    "GET vpn/xl2tpd",
}
LEGACY_POST = {
    "POST vpn/online/disconnect",
    "POST vpn/pptp",
    "POST vpn/pptpd",
    "POST vpn/users",
    "POST vpn/xl2tp",
    "POST vpn/xl2tpd",
}


def transform_nav(text: str) -> str:
    text = text.replace("    to: '/advanced/vpn/pptpd',", "    to: '/advanced/vpn/wireguard-client',", 1)
    block = re.compile(
        r"        children: \[\n"
        r"          \{ to: '/advanced/vpn/pptpd'.*?\n"
        r"          \{ to: '/advanced/vpn/wireguard-client'.*?\n"
        r"        \],\n",
        re.DOTALL,
    )
    replacement = (
        "        children: [\n"
        "          { to: '/advanced/vpn/wireguard-client', labelKey: 'nav.vpnWgClient', icon: 'speed', native: true },\n"
        "        ],\n"
    )
    return block.sub(replacement, text, count=1)


def transform_router(text: str) -> str:
    block = re.compile(
        r"        // VPN\n"
        r"        \{\n"
        r"          path: 'advanced/vpn/pptpd',.*?"
        r"          meta: \{ title: '用户状态' \},\n"
        r"        \},\n",
        re.DOTALL,
    )
    replacement = (
        "        // VPN\n"
        "        { path: 'advanced/vpn/:legacy(pptpd|xl2tpd|pptp|xl2tp|users|status)', redirect: '/advanced/vpn/wireguard-client' },\n"
    )
    text = block.sub(replacement, text, count=1)
    text = text.replace(
        "          redirect: navAdapterMode() === 'device' ? '/advanced/vpn/wireguard-client' : '/advanced/vpn/pptpd',\n",
        "          redirect: '/advanced/vpn/wireguard-client',\n",
        2,
    )
    return text


def transform_contract(text: str) -> str:
    data = json.loads(text)
    drop = LEGACY_GET | LEGACY_POST
    data["required_routes"] = [route for route in data["required_routes"] if route not in drop]
    return json.dumps(data, indent=2) + "\n"


def transform_nav_spec(text: str) -> str:
    text = text.replace(
        "  it('matches factory menulist leaf count (28)', () => {\n"
        "    const paths = primaryNav.flatMap((item) => {\n"
        "      const leaves = navLeaves(item).filter((c) => !c.native)\n"
        "      return leaves.length ? leaves.map((c) => c.to) : [item.to]\n"
        "    })\n"
        "    expect(paths).toHaveLength(28)\n"
        "  })",
        "  it('exposes only the managed WireGuard client', () => {\n"
        "    const advanced = primaryNav.find((item) => item.key === 'advanced')\n"
        "    expect(advanced?.to).toBe('/advanced/vpn/wireguard-client')\n"
        "    expect(advanced?.sections?.[0]?.children.map((child) => child.to)).toEqual([\n"
        "      '/advanced/vpn/wireguard-client',\n"
        "    ])\n"
        "  })\n\n"
        "  it('redirects retired VPN bookmarks and default advanced links to smart acceleration', async () => {\n"
        "    const { default: router } = await import('./router')\n"
        "    for (const suffix of ['pptp', 'pptpd', 'xl2tp', 'xl2tpd', 'users', 'status']) {\n"
        "      const path = `/advanced/vpn/${suffix}`\n"
        "      expect(findNavChildByPath(path)).toBeNull()\n"
        "      expect(router.resolve(path).matched.at(-1)?.redirect).toBe('/advanced/vpn/wireguard-client')\n"
        "    }\n"
        "    for (const path of ['/advanced', '/advanced/vpn']) {\n"
        "      expect(router.resolve(path).matched.at(-1)?.redirect).toBe('/advanced/vpn/wireguard-client')\n"
        "    }\n"
        "    expect(router.resolve('/advanced/vpn/openvpn').name).toBe('vpn-openvpn')\n"
        "    expect(router.resolve('/advanced/vpn/wireguard-client').name).toBe('vpn-wireguard-client')\n"
        "  })",
        1,
    )
    text = text.replace(
        "describe('filterNavChildren', () => {\n"
        "  const vpnSection = primaryNav.find((item) => item.key === 'advanced')!.sections!.find((s) => s.labelKey === 'nav.groupVpn')!\n"
        "    .children\n\n"
        "  it('shows only smart acceleration on device builds', () => {\n"
        "    vi.stubEnv('VITE_ROUTER_ADAPTER', 'device')\n"
        "    expect(filterNavChildren(vpnSection).map((c) => c.to)).toEqual(['/advanced/vpn/wireguard-client'])\n"
        "    vi.unstubAllEnvs()\n"
        "  })\n\n"
        "  it('hides wireguard on factory builds', () => {\n"
        "    vi.stubEnv('VITE_ROUTER_ADAPTER', 'factory')\n"
        "    expect(filterNavChildren(vpnSection).map((c) => c.to)).not.toContain('/advanced/vpn/wireguard-client')\n"
        "    expect(filterNavChildren(vpnSection)).toHaveLength(6)\n"
        "    vi.unstubAllEnvs()\n"
        "  })\n\n"
        "  it('treats mp716 API base as device nav when adapter unset', () => {\n"
        "    vi.stubEnv('VITE_ROUTER_ADAPTER', '')\n"
        "    vi.stubEnv('VITE_API_BASE', '/cgi-bin/mp716')\n"
        "    expect(navAdapterMode()).toBe('device')\n"
        "    expect(filterNavChildren(vpnSection).map((c) => c.to)).toEqual(['/advanced/vpn/wireguard-client'])\n"
        "    vi.unstubAllEnvs()\n"
        "  })\n})\n\n"
        "describe('visibleNavSections', () => {\n"
        "  const advanced = primaryNav.find((item) => item.key === 'advanced')!\n\n"
        "  it('drops empty VPN factory group on device', () => {\n"
        "    vi.stubEnv('VITE_ROUTER_ADAPTER', 'device')\n"
        "    const vpn = visibleNavSections(advanced).find((s) => s.labelKey === 'nav.groupVpn')\n"
        "    expect(vpn?.children.map((c) => c.to)).toEqual(['/advanced/vpn/wireguard-client'])\n"
        "    vi.unstubAllEnvs()\n"
        "  })\n})\n\n",
        "",
        1,
    )
    text = text.replace(
        "    expect(findNavChildByPath('/advanced/vpn/pptpd')?.labelKey).toBe('nav.vpnPptpd')",
        "    expect(findNavChildByPath('/advanced/vpn/pptpd')).toBeNull()",
        1,
    )
    text = text.replace("import { describe, expect, it, vi }", "import { describe, expect, it }", 1)
    for name in ("filterNavChildren", "navAdapterMode", "visibleNavSections"):
        text = text.replace(f"  {name},\n", "", 1)
    return text


def main() -> int:
    with tempfile.TemporaryDirectory() as temp:
        before = Path(temp) / "before"
        after = Path(temp) / "after"
        before.mkdir()
        after.mkdir()
        for name in PROFILE:
            source = WEB / name
            before_path = before / name
            after_path = after / name
            before_path.parent.mkdir(parents=True, exist_ok=True)
            after_path.parent.mkdir(parents=True, exist_ok=True)
            text = source.read_text(encoding="utf-8")
            before_path.write_text(text, encoding="utf-8", newline="\n")
            if name.endswith("nav.ts"):
                text = transform_nav(text)
            elif name.endswith("router/index.ts"):
                text = transform_router(text)
            elif name.endswith("native-web-contract.json"):
                text = transform_contract(text)
            elif name.endswith("nav.spec.ts"):
                text = transform_nav_spec(text)
            after_path.write_text(text, encoding="utf-8", newline="\n")
        proc = subprocess.run(
            ["git", "-c", "diff.suppressBlankEmpty=true", "diff", "--no-index",
             "--src-prefix=a/", "--dst-prefix=b/", "before", "after"],
            cwd=temp,
            capture_output=True,
            text=True,
            check=False,
        )
        diff = proc.stdout
        if proc.returncode not in (0, 1) or not diff.strip():
            sys.stderr.write(proc.stderr or "patch generation failed\n")
            return 1
        # git diff names paths after/before; normalize to patch layout.
        diff = diff.replace("b/before/", "a/").replace("a/before/", "a/")
        diff = diff.replace("b/after/", "b/").replace("a/after/", "a/")
        PATCH.write_text(diff, encoding="utf-8", newline="\n")
    print(f"wrote {PATCH}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
