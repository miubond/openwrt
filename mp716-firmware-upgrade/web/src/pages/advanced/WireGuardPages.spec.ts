import { mount, flushPromises } from '@vue/test-utils'
import { createPinia } from 'pinia'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import WireGuardClientPage from './WireGuardClientPage.vue'

const api = vi.hoisted(() => ({
  getWireGuardStatus: vi.fn(),
  updateWireGuardClient: vi.fn(),
  importWireGuardClient: vi.fn(),
  updateOpenVpn: vi.fn(),
  uploadOpenVpn: vi.fn(),
}))
vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: (s: string) => s }) }))
vi.mock('@/api', () => ({
  getRouterApi: () => api,
  unwrap: (r: { ok: boolean; data: unknown; message?: string }) => {
    if (!r.ok) throw new Error(r.message)
    return r.data
  },
  formatApiError: (e: Error) => e.message,
}))

function client(patch: Record<string, unknown> = {}) {
  return {
    available: true,
    missing: [],
    cloudManaged: true,
    webCanToggle: false,
    webEditable: false,
    controlSource: 'cloud',
    client: {
      enabled: true,
      up: true,
      error: false,
      address: '10.66.66.5/32',
      endpoint: '154.204.30.43:51820',
      ifaceState: 'up',
      handshakeState: 'recent',
      latestHandshake: 1,
      handshakeAgeSec: 12,
      rxBytes: 2048,
      txBytes: 1024,
      errors: [],
      probe: { state: 'ok', target: '10.66.66.1', reason: 'ok', ageSec: 1 },
      ...patch,
    },
  }
}

let wrapper: ReturnType<typeof mount>
let hidden = false
beforeEach(() => {
  hidden = false
  Object.defineProperty(document, 'hidden', { configurable: true, get: () => hidden })
  vi.useFakeTimers()
  api.getWireGuardStatus.mockResolvedValue({ ok: true, data: client({ up: false, ifaceState: 'down', handshakeState: 'none', handshakeAgeSec: -1, probe: { state: 'skipped', target: '', reason: 'iface-down', ageSec: -1 } }) })
})
afterEach(() => {
  wrapper?.unmount()
  vi.clearAllTimers()
  vi.useRealTimers()
  vi.resetAllMocks()
})

async function open() {
  wrapper = mount(WireGuardClientPage, { global: { plugins: [createPinia()] } })
  await flushPromises()
}

describe('WireGuard client page', () => {
  it('shows enable and connection state without local write controls', async () => {
    await open()
    expect(wrapper.text()).toContain('wg.enableStatus')
    expect(wrapper.text()).toContain('wg.connectionStatus')
    expect(wrapper.text()).toContain('wg.stateEnabled')
    expect(wrapper.text()).toContain('wg.heroConnErrorTitle')
    expect(wrapper.text()).toContain('wg.connError')
    expect(wrapper.text()).toContain('wg.cloudManagedHint')
    expect(wrapper.text()).toContain('wg.techDetails')
    expect(wrapper.get('details').attributes()).toHaveProperty('open')
    expect(wrapper.text()).not.toContain('10.66.66.5/32')
    expect(wrapper.text()).not.toContain('154.204.30.43:51820')
    expect(wrapper.find('input').exists()).toBe(false)
    expect(wrapper.find('textarea').exists()).toBe(false)
    expect(wrapper.findAll('button').length).toBe(0)
    expect(api.updateWireGuardClient).not.toHaveBeenCalled()
    expect(api.importWireGuardClient).not.toHaveBeenCalled()
    expect(api.updateOpenVpn).not.toHaveBeenCalled()
    expect(api.uploadOpenVpn).not.toHaveBeenCalled()
  })

  it('does not present a saved address while disabled', async () => {
    api.getWireGuardStatus.mockResolvedValue({
      ok: true,
      data: client({ enabled: false, up: false, ifaceState: 'disabled', handshakeState: 'none', handshakeAgeSec: -1, address: '10.66.66.5/32' }),
    })
    await open()
    expect(wrapper.text()).toContain('wg.heroDisabledTitle')
    expect(wrapper.text()).toContain('wg.badgeDisabled')
    expect(wrapper.text()).toContain('wg.stateDisabled')
    expect(wrapper.text()).not.toContain('10.66.66.5/32')
    expect(wrapper.text()).not.toContain('wg.connConnected')
  })

  it('shows live tunnel fields inside details only when connected', async () => {
    api.getWireGuardStatus.mockResolvedValue({ ok: true, data: client() })
    await open()
    expect(wrapper.text()).toContain('wg.heroConnectedTitle')
    expect(wrapper.text()).toContain('wg.badgeRunning')
    expect(wrapper.text()).toContain('wg.connConnected')
    expect(wrapper.text()).toContain('wg.manageCloud')
    expect(wrapper.get('details').attributes()).toHaveProperty('open')
    expect(wrapper.text()).toContain('10.66.66.5/32')
    expect(wrapper.text()).toContain('154.204.30.43:51820')
    expect(wrapper.text()).toContain('2.0 KB')
    expect(wrapper.text()).toContain('1.0 KB')
  })

  it('reports cloud management when the agent closes local writes', async () => {
    api.getWireGuardStatus.mockResolvedValue({
      ok: true,
      data: { ...client(), cloudManaged: false, controlSource: 'local', webEditable: false, webCanToggle: false },
    })
    await open()
    expect(wrapper.text()).toContain('wg.manageCloud')
    expect(wrapper.text()).not.toContain('wg.manageLocal')
  })

  it.each([
    ['connecting', { handshakeState: 'none', handshakeAgeSec: -1 }, 'wg.heroConnectingTitle'],
    ['reconnecting', { handshakeState: 'stale', handshakeAgeSec: 400 }, 'wg.heroReconnectingTitle'],
    ['config-error', { error: true, ifaceState: 'error' }, 'wg.heroConfigErrorTitle'],
    ['unknown', { handshakeState: undefined, handshakeAgeSec: Number.NaN }, 'wg.heroUnknownTitle'],
  ] as const)('renders %s from runtime data', async (_name, patch, title) => {
    await api.getWireGuardStatus.mockResolvedValue({ ok: true, data: client(patch) })
    await open()
    expect(wrapper.text()).toContain(title)
    expect(wrapper.text()).not.toContain('wg.connConnected')
    expect(wrapper.text()).not.toContain('10.66.66.5/32')
  })

  it('stops polling while the page is hidden', async () => {
    await open()
    expect(api.getWireGuardStatus).toHaveBeenCalledTimes(1)
    await vi.advanceTimersByTimeAsync(15_000)
    const calls = api.getWireGuardStatus.mock.calls.length
    expect(calls).toBeGreaterThan(1)
    hidden = true
    document.dispatchEvent(new Event('visibilitychange'))
    await vi.advanceTimersByTimeAsync(30_000)
    expect(api.getWireGuardStatus).toHaveBeenCalledTimes(calls)
    hidden = false
    document.dispatchEvent(new Event('visibilitychange'))
    await flushPromises()
    expect(api.getWireGuardStatus.mock.calls.length).toBe(calls + 1)
  })
})
