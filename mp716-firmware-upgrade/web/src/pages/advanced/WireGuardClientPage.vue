<script setup lang="ts">
import { computed, onMounted, onUnmounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import UiCard from '@/components/UiCard.vue'
import StatusBadge from '@/components/StatusBadge.vue'
import LoadingState from '@/components/LoadingState.vue'
import { formatApiError, getRouterApi, unwrap } from '@/api'
import type { WireGuardStatus } from '@/api'
import { handshakeText, runtimeBadge, runtimeKind, trafficRx, trafficTx } from './wireguard'

const { t } = useI18n()
const report = ref<WireGuardStatus | null>(null)
const loading = ref(true)
const error = ref('')
const client = computed(() => report.value?.client)
const badge = computed(() => runtimeBadge(runtimeKind(report.value, client.value)))
let timer: ReturnType<typeof setInterval> | undefined
let active = true
let fetching = false

async function refresh() {
  if (fetching) return
  fetching = true
  try {
    const data = unwrap(await getRouterApi().getWireGuardStatus())
    if (active) { report.value = data; error.value = '' }
  } catch (e) {
    if (active) error.value = formatApiError(e, t)
  } finally {
    fetching = false
    if (active) loading.value = false
  }
}
onMounted(() => {
  void refresh()
  timer = setInterval(() => void refresh(), 15_000)
})
onUnmounted(() => { active = false; clearInterval(timer) })
</script>

<template>
  <div class="wg-page">
    <LoadingState v-if="loading" />
    <UiCard v-else icon="activity" :title="t('wg.statusTitle')">
      <template #actions>
        <StatusBadge :status="badge.status" :label="t(badge.labelKey)" />
      </template>
      <p class="cloud-hint">{{ t('wg.cloudManagedHint') }}</p>
      <p v-if="error" role="alert" class="error">{{ error }}</p>
      <div v-if="client" class="status-grid">
        <div><span>{{ t('wg.enableClient') }}</span><strong>{{ t(client.enabled ? 'common.on' : 'common.off') }}</strong></div>
        <div><span>{{ t('wg.ifaceState') }}</span><strong>{{ t(client.up ? 'wg.ifaceUp' : 'wg.ifaceDown') }}</strong></div>
        <div><span>{{ t('wg.tunnelAddress') }}</span><strong>{{ client.address || '—' }}</strong></div>
        <div><span>{{ t('wg.endpoint') }}</span><strong>{{ client.endpoint || '—' }}</strong></div>
        <div><span>{{ t('wg.latestHandshake') }}</span><strong>{{ handshakeText(client, t) }}</strong></div>
        <div><span>{{ t('wg.rx') }}</span><strong>{{ trafficRx(client) }}</strong></div>
        <div><span>{{ t('wg.tx') }}</span><strong>{{ trafficTx(client) }}</strong></div>
      </div>
    </UiCard>
  </div>
</template>

<style scoped>
.wg-page { max-width: 1100px; margin: 0 auto; }
.cloud-hint { margin: 0 0 24px; color: var(--text-secondary, #666); line-height: 1.6; }
.status-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr)); gap: 24px; }
.status-grid > div { display: flex; flex-direction: column; gap: 8px; min-width: 0; }
.status-grid span { color: var(--text-secondary, #666); font-size: 13px; }
.status-grid strong { font-size: 14px; font-weight: 500; overflow-wrap: anywhere; }
.error { color: var(--danger, #c43c3c); }
</style>
