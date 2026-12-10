import { computed, onUnmounted, ref, type Ref } from 'vue'
import { useRouter } from 'vue-router'
import { getRouterApi } from '@/api'
import type { FirmwareServices, PreLoginConfig } from '@/api/types'
import { useAuthStore } from '@/stores/auth'

const FIRST_PROBE_MS = 10_000
const PROBE_EVERY_MS = 5_000
const MAX_PROBE_INTERVAL_MS = 15_000
const MIN_BACK_MS = 120_000
const GIVE_UP_MS = 480_000

export type RebootWaitPhase = 'idle' | 'down' | 'back' | 'failed' | 'timeout'

/** 刷写/重启后探测设备恢复（与 RebootOnlyPage 一致） */
export function useDeviceRebootWait(upgrade = false, expectedVersion = '') {
  const router = useRouter()
  const auth = useAuthStore()
  const phase = ref<RebootWaitPhase>('idle')
  const elapsedSec = ref(0)
  const firmwareServices = ref<FirmwareServices>()
  let startedAt = 0
  let probeInterval = PROBE_EVERY_MS
  let seenDown = false
  let probeTimer: number | undefined
  let clockTimer: number | undefined
  let stopped = false

  const waiting = computed(() => phase.value !== 'idle')
  const elapsedText = computed(() => {
    const m = Math.floor(elapsedSec.value / 60)
    const s = elapsedSec.value % 60
    return `${m}:${String(s).padStart(2, '0')}`
  })

  function clearTimers() {
    if (probeTimer !== undefined) window.clearTimeout(probeTimer)
    if (clockTimer !== undefined) window.clearInterval(clockTimer)
    probeTimer = undefined
    clockTimer = undefined
  }

  async function probe() {
    if (stopped) return
    let preLogin: PreLoginConfig | undefined
    try {
      const result = await getRouterApi().getPreLoginConfig(upgrade)
      if (result.ok) preLogin = result.data
    } catch { /* The device may be rebooting. */ }
    if (stopped) return
    const elapsed = Date.now() - startedAt
    if (!preLogin) seenDown = true
    if (upgrade && preLogin?.firmwareBoot) {
      const boot = preLogin.firmwareBoot
      const matchesTarget = expectedVersion ? boot.expectedVersion === expectedVersion : seenDown
      if (matchesTarget && boot.state === 'SUCCESS' && preLogin.firmwareVersion === boot.expectedVersion) {
        phase.value = 'back'
        firmwareServices.value = preLogin.firmwareServices
        if (firmwareServices.value && Object.values(firmwareServices.value).every((state) => state !== 'waiting')) {
          clearTimers()
          return
        }
      } else if (matchesTarget && seenDown && boot.state === 'FAILED') {
        phase.value = 'failed'
        clearTimers()
        return
      }
    } else if (!upgrade && preLogin && (seenDown || elapsed >= MIN_BACK_MS)) {
      phase.value = 'back'
      clearTimers()
      auth.setSession(null)
      await router.replace({ name: 'login' })
      return
    }
    if (elapsed >= GIVE_UP_MS) {
      if (phase.value !== 'back') phase.value = 'timeout'
      clearTimers()
      return
    }
    probeTimer = window.setTimeout(() => void probe(), seenDown ? PROBE_EVERY_MS : probeInterval)
    probeInterval = Math.min(probeInterval * 2, MAX_PROBE_INTERVAL_MS)
  }

  function startWaiting() {
    stopped = false
    startedAt = Date.now()
    seenDown = false
    probeInterval = PROBE_EVERY_MS
    elapsedSec.value = 0
    firmwareServices.value = undefined
    phase.value = 'down'
    clockTimer = window.setInterval(() => {
      elapsedSec.value = Math.floor((Date.now() - startedAt) / 1000)
    }, 1000)
    probeTimer = window.setTimeout(() => void probe(), FIRST_PROBE_MS)
  }

  function goLogin() {
    auth.setSession(null)
    void router.replace({ name: 'login' })
  }

  function stop() {
    stopped = true
    clearTimers()
    phase.value = 'idle'
  }

  onUnmounted(() => stop())

  return { phase, waiting, elapsedText, firmwareServices, startWaiting, goLogin, stop } satisfies {
    phase: Ref<RebootWaitPhase>
    waiting: Ref<boolean>
    elapsedText: Ref<string>
    firmwareServices: Ref<FirmwareServices | undefined>
    startWaiting: () => void
    goLogin: () => void
    stop: () => void
  }
}
