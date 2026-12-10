<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import UiCard from '@/components/UiCard.vue'
import UiIcon from '@/components/UiIcon.vue'
import StatusBadge from '@/components/StatusBadge.vue'
import LoadingState from '@/components/LoadingState.vue'
import { formatApiError, getRouterApi, unwrap } from '@/api'
import type { WireGuardStatus } from '@/api'
import type { IconName } from '@/components/icons'
import { useToastStore } from '@/stores/toast'
import { handshakeText, productState, trafficRx, trafficTx, type WgProductState } from './wireguard'

const { t } = useI18n()
const toast = useToastStore()
const loading = ref(true)
const report = ref<WireGuardStatus | null>(null)

let timer: ReturnType<typeof setInterval> | undefined

/** 真机放宽轮询；模拟环境更勤以便观察状态变化 */
const isNative = import.meta.env.VITE_ROUTER_ADAPTER === 'device'
const STATUS_POLL_MS = isNative ? 15_000 : 5_000

const client = computed(() => report.value?.client ?? null)
const state = computed(() => productState(report.value, client.value))
const enabled = computed(() => !!client.value?.enabled)
/** 只有已连接才展示隧道地址、Endpoint、握手和流量，避免把未启用配置当成运行数据 */
const live = computed(() => state.value === 'connected')

const view = computed(() => {
  const views: Record<WgProductState, { tone: 'up' | 'down' | 'warn' | 'unknown'; icon: IconName; badge: string; title: string; desc: string; conn: string }> = {
    disabled: { tone: 'unknown', icon: 'speed', badge: t('wg.badgeDisabled'), title: t('wg.heroDisabledTitle'), desc: t('wg.heroDisabledDesc'), conn: t('wg.connIdle') },
    connecting: { tone: 'warn', icon: 'refresh', badge: t('wg.badgeConnecting'), title: t('wg.heroConnectingTitle'), desc: t('wg.heroConnectingDesc'), conn: t('wg.connConnecting') },
    connected: { tone: 'up', icon: 'check', badge: t('wg.badgeRunning'), title: t('wg.heroConnectedTitle'), desc: t('wg.heroConnectedDesc'), conn: t('wg.connConnected') },
    reconnecting: { tone: 'warn', icon: 'refresh', badge: t('wg.badgeReconnecting'), title: t('wg.heroReconnectingTitle'), desc: t('wg.heroReconnectingDesc'), conn: t('wg.badgeReconnecting') },
    'config-error': { tone: 'down', icon: 'alert', badge: t('wg.badgeConfigError'), title: t('wg.heroConfigErrorTitle'), desc: t('wg.heroConfigErrorDesc'), conn: t('wg.connConfigError') },
    'conn-error': { tone: 'down', icon: 'alert', badge: t('wg.badgeConnError'), title: t('wg.heroConnErrorTitle'), desc: t('wg.heroConnErrorDesc'), conn: t('wg.connError') },
    unknown: { tone: 'unknown', icon: 'activity', badge: t('wg.badgeUnknown'), title: t('wg.heroUnknownTitle'), desc: t('wg.heroUnknownDesc'), conn: t('wg.connUnknown') },
  }
  return views[state.value]
})

const ifaceLabel = computed(() => {
  const current = client.value
  if (!current?.enabled || !current.up || current.ifaceState === 'down' || current.ifaceState === 'disabled') return t('wg.ifaceDown')
  if (current.error || current.ifaceState === 'error') return t('wg.stateError')
  return t('wg.ifaceUp')
})

const manageLabel = computed(() => {
  const current = report.value
  if (!current) return '—'
  const writesClosed = current.webEditable === false && current.webCanToggle === false
  if (current.cloudManaged || current.controlSource === 'cloud' || writesClosed) return t('wg.manageCloud')
  if (current.controlSource === 'local') return t('wg.manageLocal')
  return '—'
})

function stopPoll() {
  if (timer) clearInterval(timer)
  timer = undefined
}

async function refreshStatus(quiet = false) {
  try {
    report.value = unwrap(await getRouterApi().getWireGuardStatus())
  } catch (e) {
    if (!quiet) toast.error(formatApiError(e, t))
  }
}

function startPoll() {
  stopPoll()
  if (document.hidden) return
  timer = setInterval(() => void refreshStatus(true), STATUS_POLL_MS)
}

function handleVisibility() {
  if (document.hidden) {
    stopPoll()
    return
  }
  void refreshStatus(true)
  startPoll()
}

async function load() {
  loading.value = true
  stopPoll()
  try {
    await refreshStatus(false)
    startPoll()
  } finally {
    loading.value = false
  }
}

onMounted(() => {
  document.addEventListener('visibilitychange', handleVisibility)
  void load()
})
onUnmounted(() => {
  document.removeEventListener('visibilitychange', handleVisibility)
  stopPoll()
})
</script>

<template>
  <div class="wg-page">
    <LoadingState v-if="loading" />
    <UiCard v-else class="wg-card" icon="activity" :title="t('wg.statusTitle')">
      <template #actions>
        <StatusBadge :status="view.tone" :label="view.badge" />
      </template>

      <div class="hero">
        <div class="hero-icon" :class="view.tone">
          <UiIcon :name="view.icon" :size="28" />
        </div>
        <div>
          <h2 class="hero-title">{{ view.title }}</h2>
          <p class="hero-desc">{{ view.desc }}</p>
        </div>
      </div>

      <div class="summary">
        <div class="summary-item">
          <span class="status-label">{{ t('wg.enableStatus') }}</span>
          <strong class="summary-value">{{ enabled ? t('wg.stateEnabled') : t('wg.stateDisabled') }}</strong>
        </div>
        <div class="summary-item">
          <span class="status-label">{{ t('wg.connectionStatus') }}</span>
          <strong class="summary-value" :class="view.tone">{{ view.conn }}</strong>
        </div>
      </div>

      <p class="cloud-hint">
        <UiIcon name="lock" :size="15" />
        <span>{{ t('wg.cloudManagedHint') }}</span>
      </p>

      <details class="tech" open>
        <summary>{{ t('wg.techDetails') }}</summary>
        <div class="tech-grid">
          <div class="status-item">
            <span class="status-label">{{ t('wg.ifaceState') }}</span>
            <span class="status-value">{{ ifaceLabel }}</span>
          </div>
          <div class="status-item">
            <span class="status-label">{{ t('wg.tunnelAddress') }}</span>
            <span class="status-value">{{ live && client?.address ? client.address : '—' }}</span>
          </div>
          <div class="status-item">
            <span class="status-label">{{ t('wg.latestHandshake') }}</span>
            <span class="status-value">{{ live ? handshakeText(client ?? undefined, t) : '—' }}</span>
          </div>
          <div class="status-item">
            <span class="status-label">{{ t('wg.rx') }}</span>
            <span class="status-value">{{ live ? trafficRx(client ?? undefined) : '—' }}</span>
          </div>
          <div class="status-item">
            <span class="status-label">{{ t('wg.tx') }}</span>
            <span class="status-value">{{ live ? trafficTx(client ?? undefined) : '—' }}</span>
          </div>
          <div class="status-item">
            <span class="status-label">{{ t('wg.manageMode') }}</span>
            <span class="status-value">{{ manageLabel }}</span>
          </div>
        </div>
      </details>
    </UiCard>
  </div>
</template>

<style scoped>
.wg-page {
  width: 100%;
}

.wg-page :deep(.wg-card > .head) {
  box-sizing: border-box;
  min-height: 56px;
  padding: 14px 20px;
  border-bottom: 1px solid var(--color-border);
  align-items: center;
}

.wg-page :deep(.wg-card > .body) {
  padding: 20px;
}

.hero {
  display: flex;
  align-items: center;
  gap: 16px;
}

.hero-icon {
  display: grid;
  place-items: center;
  width: 64px;
  height: 64px;
  border-radius: 16px;
  background: var(--color-bg-muted);
  color: var(--color-muted);
}

.hero-icon.up {
  background: var(--color-success-soft);
  color: var(--color-success);
}

.hero-icon.warn {
  background: var(--color-warning-soft);
  color: var(--color-warning);
}

.hero-icon.down {
  background: var(--color-danger-soft);
  color: var(--color-danger);
}

.hero-title {
  margin: 0;
  font-size: 18px;
  font-weight: 650;
  line-height: 1.4;
  color: var(--color-title);
}

.hero-desc {
  margin: 4px 0 0;
  font-size: 13px;
  line-height: 1.5;
  color: var(--color-muted);
}

.summary {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 12px;
  margin-top: 20px;
}

.summary-item {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  gap: 8px;
  padding: 16px 18px;
  border-radius: 12px;
  background: var(--color-bg-muted);
}

.summary-value {
  font-size: 18px;
  font-weight: 650;
  line-height: 1.3;
  color: var(--color-title);
}

.summary-value.up {
  color: var(--color-success);
}

.summary-value.warn {
  color: var(--color-warning);
}

.summary-value.down {
  color: var(--color-danger);
}

.status-label {
  font-size: 12px;
  color: var(--color-muted);
}

.status-value {
  font-size: 14px;
  font-weight: 500;
  color: var(--color-title);
  word-break: break-all;
}

.cloud-hint {
  display: flex;
  align-items: center;
  gap: 8px;
  margin: 16px 0 0;
  font-size: 13px;
  line-height: 1.5;
  color: var(--color-muted);
}

.tech {
  margin-top: 16px;
  padding-top: 4px;
  border-top: 1px solid var(--color-border);
}

.tech > summary {
  display: flex;
  align-items: center;
  justify-content: space-between;
  padding: 16px 0 12px;
  font-size: 14px;
  font-weight: 600;
  color: var(--color-title);
  cursor: pointer;
  list-style: none;
}

.tech > summary::-webkit-details-marker {
  display: none;
}

.tech > summary::after {
  content: '';
  width: 8px;
  height: 8px;
  margin-right: 4px;
  border-right: 1.5px solid var(--color-muted);
  border-bottom: 1.5px solid var(--color-muted);
  transform: translateY(-2px) rotate(45deg);
}

.tech[open] > summary::after {
  transform: translateY(2px) rotate(-135deg);
}

.status-item {
  display: flex;
  flex-direction: column;
  align-items: flex-start;
  gap: 8px;
}

.tech-grid {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 22px 40px;
  padding: 4px 0 8px;
}

@media (max-width: 640px) {
  .summary,
  .tech-grid {
    grid-template-columns: 1fr;
  }
}
</style>
