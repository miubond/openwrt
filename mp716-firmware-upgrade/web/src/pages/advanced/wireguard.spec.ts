import { describe, expect, it } from 'vitest'
import { connectionKind, productState, routeConflicts, runtimeKind } from './wireguard'
import type { WireGuardClientStatus, WireGuardStatus } from '@/api'

function status(client: Partial<WireGuardClientStatus>, available = true): WireGuardStatus {
  return {
    available,
    missing: available ? [] : ['kmod-wireguard'],
    client: {
      enabled: true,
      up: true,
      error: false,
      address: '10.73.0.2',
      endpoint: '203.0.113.5:51820',
      latestHandshake: 1,
      handshakeAgeSec: 30,
      rxBytes: 1,
      txBytes: 1,
      ...client,
    },
  }
}

describe('wireguard runtime', () => {
  it('does not treat an up interface as connected', () => {
    const report = status({ handshakeAgeSec: -1, latestHandshake: 0, probe: { state: 'skipped', target: '', reason: 'no-target', ageSec: -1 } })
    expect(runtimeKind(report, report.client)).toBe('handshaking')
  })

  it('does not treat a stale handshake as a dead tunnel', () => {
    const report = status({ handshakeAgeSec: 400, probe: { state: 'ok', target: '10.73.0.1', reason: 'ok', ageSec: 0 } })
    expect(runtimeKind(report, report.client)).toBe('handshake-stale')
  })

  it('shows probe failure separately from handshake', () => {
    const report = status({ handshakeAgeSec: 20, probe: { state: 'fail', target: '10.73.0.1', reason: 'ping-failed', ageSec: 0 } })
    expect(runtimeKind(report, report.client)).toBe('probe-fail')
  })

  it('flags AllowedIPs that overlap LAN', () => {
    expect(routeConflicts(['192.168.199.0/24'], [{ label: 'lan', cidr: '192.168.199.0/24' }])).toEqual([
      { label: 'lan', cidr: '192.168.199.0/24' },
    ])
    expect(routeConflicts(['10.73.0.0/24'], [{ label: 'lan', cidr: '192.168.199.0/24' }])).toEqual([])
  })

  it('maps the seven product states without treating iface up as connected', () => {
    const disabled = status({ enabled: false, up: true, address: '10.66.66.5/32', handshakeState: 'recent', handshakeAgeSec: 12 })
    expect(productState(disabled, disabled.client)).toBe('disabled')
    const connecting = status({ up: true, ifaceState: 'up', handshakeState: 'none', handshakeAgeSec: -1, address: '10.66.66.5/32' })
    expect(productState(connecting, connecting.client)).toBe('connecting')
    const connected = status({ handshakeState: 'recent', handshakeAgeSec: 12, probe: { state: 'ok', target: '10.66.66.1', reason: 'ok', ageSec: 1 } })
    expect(productState(connected, connected.client)).toBe('connected')
    const stale = status({ handshakeState: 'stale', handshakeAgeSec: 400 })
    expect(productState(stale, stale.client)).toBe('reconnecting')
    const configError = status({ error: true, ifaceState: 'error' })
    expect(productState(configError, configError.client)).toBe('config-error')
    expect(productState(status({}, false), status({}, false).client)).toBe('config-error')
    const connError = status({ up: false, ifaceState: 'down', handshakeAgeSec: -1 })
    expect(productState(connError, connError.client)).toBe('conn-error')
    const probeFail = status({ handshakeAgeSec: 20, probe: { state: 'fail', target: '10.66.66.1', reason: 'ping-failed', ageSec: 0 } })
    expect(productState(probeFail, probeFail.client)).toBe('conn-error')
    const unknown = status({ handshakeState: undefined, handshakeAgeSec: Number.NaN })
    expect(productState(unknown, unknown.client)).toBe('unknown')
    expect(productState(null, null)).toBe('unknown')
  })

  it('maps product connection states for status-only UI', () => {
    expect(connectionKind('disabled')).toBe('idle')
    expect(connectionKind('handshake-recent')).toBe('connected')
    expect(connectionKind('handshaking')).toBe('reconnecting')
    expect(connectionKind('handshake-stale')).toBe('reconnecting')
    expect(connectionKind('iface-down')).toBe('disconnected')
    expect(connectionKind('probe-fail')).toBe('disconnected')
    expect(connectionKind('missing')).toBe('unavailable')
  })
})
