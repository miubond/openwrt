import type { IconName } from '@/components/icons'

export interface NavChild {
  to: string
  labelKey: string
  icon: IconName
  status?: 'ready' | 'dev' | 'limited'
  /** 原厂 menulist 之外的原生固件功能；原厂适配器下不显示，不计入 29 叶子对齐 */
  native?: boolean
  /** 自研固件产品：仅保留智能加速，隐藏 PPTP/L2TP/OpenVPN 等原厂 VPN 菜单 */
  factoryVpn?: boolean
}

export interface NavSection {
  labelKey: string
  children: NavChild[]
}

export interface PrimaryNavItem {
  key: string
  labelKey: string
  to: string
  icon: IconName
  /** 扁平二级（无线等） */
  children?: NavChild[]
  /** 分组二级（网络 / 高级，对齐原厂三级菜单） */
  sections?: NavSection[]
}

/**
 * 与 factory-www menulist 1:1（29 叶子 + 顶栏 5 类，见 docs/current-menu-factory-parity.md）。
 * Bundle 能力（DNS 独立页、DDNS、QoS、防火墙等）不进侧栏；路由已注册，见 `router/index.ts` 中 `meta.bundle` 深链。
 */
export const primaryNav: PrimaryNavItem[] = [
  {
    key: 'home',
    labelKey: 'nav.home',
    to: '/',
    icon: 'home',
  },
  {
    key: 'network',
    labelKey: 'nav.network',
    to: '/network/wan',
    icon: 'network',
    sections: [
      {
        labelKey: 'nav.groupWan',
        children: [
          { to: '/network/wan', labelKey: 'nav.wan', icon: 'wan' },
          { to: '/network/wan-status', labelKey: 'nav.wanStatus', icon: 'activity' },
        ],
      },
      {
        labelKey: 'nav.groupLan',
        children: [
          { to: '/network/lan', labelKey: 'nav.lan', icon: 'lan' },
          { to: '/network/lan-status', labelKey: 'nav.lanStatus', icon: 'clients' },
          { to: '/network/dhcp', labelKey: 'nav.dhcp', icon: 'dhcp' },
        ],
      },
    ],
  },
  {
    key: 'wifi',
    labelKey: 'nav.wifi',
    to: '/wifi/basic',
    icon: 'wifi',
    sections: [
      {
        labelKey: 'nav.groupWifi24',
        children: [
          { to: '/wifi/basic', labelKey: 'nav.wifiBasic', icon: 'wifi' },
          { to: '/wifi/advanced', labelKey: 'nav.wifiAdvanced', icon: 'advanced' },
          { to: '/wifi/acl', labelKey: 'nav.wifiAcl', icon: 'mac' },
        ],
      },
    ],
  },
  {
    key: 'devices',
    labelKey: 'nav.devices',
    to: '/devices',
    icon: 'devices',
  },
  {
    key: 'advanced',
    labelKey: 'nav.advanced',
    to: '/advanced/vpn/pptpd',
    icon: 'advanced',
    sections: [
      {
        labelKey: 'nav.groupVpn',
        children: [
          { to: '/advanced/vpn/pptpd', labelKey: 'nav.vpnPptpd', icon: 'vpn', factoryVpn: true },
          { to: '/advanced/vpn/xl2tpd', labelKey: 'nav.vpnXl2tpd', icon: 'vpn', factoryVpn: true },
          { to: '/advanced/vpn/pptp', labelKey: 'nav.vpnPptp', icon: 'vpn', factoryVpn: true },
          { to: '/advanced/vpn/xl2tp', labelKey: 'nav.vpnXl2tp', icon: 'vpn', factoryVpn: true },
          { to: '/advanced/vpn/users', labelKey: 'nav.vpnUsers', icon: 'user', factoryVpn: true },
          { to: '/advanced/vpn/status', labelKey: 'nav.vpnStatus', icon: 'clients', factoryVpn: true },
          { to: '/advanced/vpn/openvpn', labelKey: 'nav.vpnOpenvpn', icon: 'shield', factoryVpn: true },
          { to: '/advanced/vpn/wireguard-client', labelKey: 'nav.vpnWgClient', icon: 'speed', native: true },
        ],
      },
      {
        labelKey: 'nav.groupSystem',
        children: [
          { to: '/advanced/system/device', labelKey: 'nav.sysInfo', icon: 'info' },
          { to: '/advanced/system/upgrade', labelKey: 'nav.sysUpgrade', icon: 'upgrade' },
          { to: '/advanced/system/reset', labelKey: 'nav.sysReset', icon: 'dmz' },
          { to: '/advanced/system/config', labelKey: 'nav.sysBackup', icon: 'backup' },
          { to: '/advanced/system/reboot', labelKey: 'nav.sysReboot', icon: 'power' },
          { to: '/advanced/system/sche-reboot', labelKey: 'nav.sysScheReboot', icon: 'time' },
          { to: '/advanced/system/time', labelKey: 'nav.sysTime', icon: 'ntp' },
          { to: '/advanced/system/log', labelKey: 'nav.sysLogs', icon: 'logs' },
          { to: '/advanced/system/admin', labelKey: 'nav.sysPassword', icon: 'lock' },
        ],
      },
      {
        labelKey: 'nav.groupTool',
        children: [
          { to: '/advanced/tool/ping', labelKey: 'nav.toolPing', icon: 'diagnose' },
          { to: '/advanced/tool/tracert', labelKey: 'nav.toolTracert', icon: 'route' },
          { to: '/advanced/tool/dhcp-test', labelKey: 'nav.toolDhcpTest', icon: 'dhcp' },
        ],
      },
    ],
  },
]

/** 菜单过滤模式：与 VITE_ROUTER_ADAPTER 一致；嵌入 /cgi-bin/mp716 的固件包强制按自研设备处理 */
export function navAdapterMode(): 'factory' | 'device' | 'open' {
  const configured = import.meta.env.VITE_ROUTER_ADAPTER
  if (configured === 'device') return 'device'
  if (configured === 'factory') return 'factory'
  const apiBase = (import.meta.env.VITE_API_BASE as string | undefined) || ''
  if (apiBase.includes('/cgi-bin/mp716')) return 'device'
  return 'open'
}

/** 侧栏可见子项：原厂隐藏 native；自研设备仅保留智能加速等 native 项 */
export function filterNavChildren(children: NavChild[]): NavChild[] {
  const mode = navAdapterMode()
  if (mode === 'factory') return children.filter((c) => !c.native)
  if (mode === 'device') return children.filter((c) => !c.factoryVpn)
  return children
}

export function visibleNavLeaves(item: PrimaryNavItem): NavChild[] {
  if (item.sections?.length) {
    return item.sections.flatMap((s) => filterNavChildren(s.children))
  }
  return filterNavChildren(item.children || [])
}

/** 分组侧栏：去掉过滤后无子项的分组（避免空「VPN服务」标题） */
export function visibleNavSections(item: PrimaryNavItem): NavSection[] {
  if (!item.sections?.length) return []
  return item.sections
    .map((section) => ({
      ...section,
      children: filterNavChildren(section.children),
    }))
    .filter((section) => section.children.length > 0)
}

export function primaryNavTarget(item: PrimaryNavItem): string {
  if (item.key === 'advanced' && navAdapterMode() === 'device') {
    return '/advanced/vpn/wireguard-client'
  }
  return item.to
}

export function navLeaves(item: PrimaryNavItem): NavChild[] {
  if (item.sections?.length) return item.sections.flatMap((s) => s.children)
  return item.children || []
}

export function findPrimaryByPath(path: string): PrimaryNavItem {
  const normalized = path === '' ? '/' : path
  for (const item of primaryNav) {
    if (item.to === normalized) return item
    if (navLeaves(item).some((c) => c.to === normalized)) return item
    if (item.key === 'home' && normalized === '/') return item
    if (item.key !== 'home' && normalized.startsWith(`/${item.key}`)) return item
    if (item.key === 'wifi' && normalized.startsWith('/wifi')) return item
    if (item.key === 'devices' && normalized.startsWith('/devices')) return item
    if (item.key === 'advanced' && (normalized.startsWith('/advanced') || normalized.startsWith('/system')))
      return item
    if (item.key === 'network' && normalized.startsWith('/network')) return item
  }
  return primaryNav[0]
}

export function showSubnav(item: PrimaryNavItem): boolean {
  return visibleNavLeaves(item).length > 0
}

export function findNavChildByPath(path: string): NavChild | null {
  const normalized = path.split('?')[0] || '/'
  for (const item of primaryNav) {
    for (const child of navLeaves(item)) {
      if (child.to === normalized) return child
    }
  }
  return null
}
