import { mount, flushPromises } from '@vue/test-utils'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import WireGuardClientPage from './WireGuardClientPage.vue'

const api = vi.hoisted(() => ({ getWireGuardStatus: vi.fn(), updateWireGuardClient: vi.fn(), importWireGuardClient: vi.fn() }))
vi.mock('vue-i18n', () => ({ useI18n: () => ({ t: (s: string) => s }) }))
vi.mock('@/api', () => ({
  getRouterApi: () => api,
  unwrap: (r: { data: unknown }) => r.data,
  formatApiError: (e: Error) => e.message,
}))
const status = {
  available: true, missing: [],
  client: { enabled: true, up: true, error: false, address: '10.73.0.2', endpoint: '203.0.113.5:51820',
    ifaceState: 'up', handshakeState: 'recent', latestHandshake: 100, handshakeAgeSec: 30,
    rxBytes: 2048, txBytes: 1024, errors: [], probe: { state: 'ok', target: '', reason: 'ok', ageSec: 0 } },
}
let wrapper: ReturnType<typeof mount> | undefined
beforeEach(() => {
  vi.useFakeTimers()
  api.getWireGuardStatus.mockResolvedValue({ data: structuredClone(status) })
})
afterEach(() => {
  wrapper?.unmount()
  wrapper = undefined
  vi.clearAllTimers()
  vi.useRealTimers()
  vi.resetAllMocks()
})
async function open() {
  wrapper = mount(WireGuardClientPage)
  await flushPromises()
  return wrapper
}

describe('cloud managed WireGuard status', () => {
  it('shows desired enable and handshake status without configuration controls', async () => {
    const page = await open()
    expect(page.text()).toContain('common.on')
    expect(page.text()).toContain('wg.stateHandshakeRecent')
    expect(page.text()).toContain('203.0.113.5:51820')
    expect(page.text()).toContain('wg.cloudManagedHint')
    expect(page.findAll('input, textarea, select, button')).toHaveLength(0)
    expect(api.updateWireGuardClient).not.toHaveBeenCalled()
    expect(api.importWireGuardClient).not.toHaveBeenCalled()
  })
  it('does not call an up interface connected without a recent handshake', async () => {
    api.getWireGuardStatus.mockResolvedValue({ data: { ...status, client: { ...status.client, latestHandshake: 0, handshakeAgeSec: -1 } } })
    const page = await open()
    expect(page.text()).toContain('common.on')
    expect(page.text()).toContain('wg.stateWaiting')
    expect(page.text()).toContain('wg.ifaceUp')
    expect(page.text()).not.toContain('wg.stateIfaceDown')
    expect(page.text()).not.toContain('wg.stateHandshakeRecent')
  })
  it('refreshes status and stops polling after unmount', async () => {
    const page = await open()
    await vi.advanceTimersByTimeAsync(15_000)
    expect(api.getWireGuardStatus).toHaveBeenCalledTimes(2)
    page.unmount()
    wrapper = undefined
    await vi.advanceTimersByTimeAsync(30_000)
    expect(api.getWireGuardStatus).toHaveBeenCalledTimes(2)
  })
  it('retains the last status after a transient read failure', async () => {
    const page = await open()
    api.getWireGuardStatus.mockRejectedValueOnce(new Error('offline'))
    await vi.advanceTimersByTimeAsync(15_000)
    expect(page.get('[role="alert"]').text()).toBe('offline')
    expect(page.text()).toContain('203.0.113.5:51820')
    await vi.advanceTimersByTimeAsync(15_000)
    expect(page.find('[role="alert"]').exists()).toBe(false)
  })
})
