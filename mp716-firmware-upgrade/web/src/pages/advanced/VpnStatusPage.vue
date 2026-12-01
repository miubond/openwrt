<script setup lang="ts">
import { onMounted, onUnmounted, ref } from 'vue'
import { useI18n } from 'vue-i18n'
import UiCard from '@/components/UiCard.vue'
import UiModal from '@/components/UiModal.vue'
import LoadingState from '@/components/LoadingState.vue'
import { formatApiError, getRouterApi, unwrap } from '@/api'
import type { VpnOnlineUser } from '@/api'
import { useToastStore } from '@/stores/toast'

const { t } = useI18n()
const toast = useToastStore()
const loading = ref(true)
const users = ref<VpnOnlineUser[]>([])
const disconnectPid = ref('')
const POLL_MS = import.meta.env.VITE_ROUTER_ADAPTER === 'device' ? 15_000 : 5000
let timer: ReturnType<typeof setInterval> | undefined

async function load(quiet = false) {
  if (!quiet) loading.value = true
  try {
    users.value = unwrap(await getRouterApi().getVpnStatus())
  } catch (e) {
    if (!quiet) toast.error(formatApiError(e, t))
  } finally {
    loading.value = false
  }
}

async function confirmDisconnect() {
  const pid = disconnectPid.value
  disconnectPid.value = ''
  if (!pid) return
  try {
    unwrap(await getRouterApi().disconnectVpnUser(pid))
    toast.success(t('vpn.userDisconnected'))
    await load(true)
  } catch (e) {
    toast.error(formatApiError(e, t))
  }
}

onMounted(() => {
  void (async () => {
    await load()
    timer = setInterval(() => void load(true), POLL_MS)
  })()
})
onUnmounted(() => {
  if (timer) clearInterval(timer)
})
</script>

<template>
  <div>
    <LoadingState v-if="loading" />
    <UiCard v-else>
      <div class="table-wrap">
        <table class="table">
          <thead>
            <tr>
              <th>{{ t('vpn.username') }}</th>
              <th>{{ t('vpn.userType') }}</th>
              <th>{{ t('vpn.dialIp') }}</th>
              <th>{{ t('vpn.assignIp') }}</th>
              <th>{{ t('vpn.joinedAt') }}</th>
              <th class="op">{{ t('common.action') }}</th>
            </tr>
          </thead>
          <tbody>
            <tr v-if="!users.length">
              <td colspan="6" class="empty">{{ t('vpn.emptyOnlineUsers') }}</td>
            </tr>
            <tr v-for="user in users" :key="user.pid || user.username">
              <td>{{ user.username || '—' }}</td>
              <td>{{ user.type || '—' }}</td>
              <td>{{ user.dialIp || '—' }}</td>
              <td>{{ user.assignIp || '—' }}</td>
              <td>{{ user.joinedAt || '—' }}</td>
              <td class="op actions">
                <button type="button" @click="disconnectPid = user.pid">{{ t('vpn.disconnect') }}</button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </UiCard>
    <UiModal
      :open="!!disconnectPid"
      :title="t('vpn.disconnectUserTitle')"
      danger
      @close="disconnectPid = ''"
      @confirm="confirmDisconnect"
    >
      <p>{{ t('vpn.disconnectUserBody') }}</p>
      <template #confirm-label>{{ t('vpn.disconnect') }}</template>
    </UiModal>
  </div>
</template>

<style scoped>
.table-wrap {
  overflow-x: auto;
}
.table {
  width: 100%;
  border-collapse: collapse;
  font-size: 13px;
}
.table th,
.table td {
  padding: 8px 6px;
  border-bottom: 1px solid var(--color-border);
  text-align: left;
}
.table th {
  background: var(--color-table-head);
}
.table td.empty {
  text-align: center;
  color: var(--color-muted);
  padding: 1.25rem 6px;
}
.table .op {
  white-space: nowrap;
  width: 1%;
}
.actions button {
  border: 0;
  background: transparent;
  color: var(--color-danger, #b42318);
  cursor: pointer;
  padding: 0;
}
</style>
