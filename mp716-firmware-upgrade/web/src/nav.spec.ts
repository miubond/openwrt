import { describe, expect, it, vi } from 'vitest'
import {
  filterNavChildren,
  findNavChildByPath,
  findPrimaryByPath,
  navAdapterMode,
  navLeaves,
  primaryNav,
  visibleNavSections,
} from './nav'

describe('primaryNav coverage', () => {
  it('every leaf path is unique', () => {
    const paths = primaryNav.flatMap((item) => navLeaves(item).map((c) => c.to))
    expect(new Set(paths).size).toBe(paths.length)
  })

  it('matches factory menulist leaf count (28)', () => {
    const paths = primaryNav.flatMap((item) => {
      const leaves = navLeaves(item).filter((c) => !c.native)
      return leaves.length ? leaves.map((c) => c.to) : [item.to]
    })
    expect(paths).toHaveLength(28)
  })

  it('keeps native-only WireGuard client under the VPN group', () => {
    const native = primaryNav.flatMap((item) => navLeaves(item).filter((c) => c.native).map((c) => c.to))
    expect(native).toEqual(['/advanced/vpn/wireguard-client'])
    expect(findPrimaryByPath('/advanced/vpn/wireguard-client').key).toBe('advanced')
  })
})

describe('filterNavChildren', () => {
  const vpnSection = primaryNav.find((item) => item.key === 'advanced')!.sections!.find((s) => s.labelKey === 'nav.groupVpn')!
    .children

  it('shows only smart acceleration on device builds', () => {
    vi.stubEnv('VITE_ROUTER_ADAPTER', 'device')
    expect(filterNavChildren(vpnSection).map((c) => c.to)).toEqual(['/advanced/vpn/wireguard-client'])
    vi.unstubAllEnvs()
  })

  it('hides wireguard on factory builds', () => {
    vi.stubEnv('VITE_ROUTER_ADAPTER', 'factory')
    expect(filterNavChildren(vpnSection).map((c) => c.to)).not.toContain('/advanced/vpn/wireguard-client')
    expect(filterNavChildren(vpnSection)).toHaveLength(6)
    vi.unstubAllEnvs()
  })

  it('treats mp716 API base as device nav when adapter unset', () => {
    vi.stubEnv('VITE_ROUTER_ADAPTER', '')
    vi.stubEnv('VITE_API_BASE', '/cgi-bin/mp716')
    expect(navAdapterMode()).toBe('device')
    expect(filterNavChildren(vpnSection).map((c) => c.to)).toEqual(['/advanced/vpn/wireguard-client'])
    vi.unstubAllEnvs()
  })
})

describe('visibleNavSections', () => {
  const advanced = primaryNav.find((item) => item.key === 'advanced')!

  it('drops empty VPN factory group on device', () => {
    vi.stubEnv('VITE_ROUTER_ADAPTER', 'device')
    const vpn = visibleNavSections(advanced).find((s) => s.labelKey === 'nav.groupVpn')
    expect(vpn?.children.map((c) => c.to)).toEqual(['/advanced/vpn/wireguard-client'])
    vi.unstubAllEnvs()
  })
})

describe('findNavChildByPath', () => {
  it('resolves new network and wifi entries', () => {
    expect(findNavChildByPath('/advanced/vpn/openvpn')).toBeNull()
    expect(findNavChildByPath('/network/wan')?.labelKey).toBe('nav.wan')
    expect(findNavChildByPath('/network/dns')).toBeNull()
    expect(findNavChildByPath('/network/qos')).toBeNull()
    expect(findNavChildByPath('/wifi/clients')).toBeNull()
    expect(findNavChildByPath('/advanced/security/dmz')).toBeNull()
    expect(findNavChildByPath('/advanced/vpn/pptpd')?.labelKey).toBe('nav.vpnPptpd')
  })
})

describe('findPrimaryByPath', () => {
  it('keeps network active for all /network/* pages', () => {
    expect(findPrimaryByPath('/network/ddns').key).toBe('network')
    expect(findPrimaryByPath('/network/wan-status').key).toBe('network')
  })
})