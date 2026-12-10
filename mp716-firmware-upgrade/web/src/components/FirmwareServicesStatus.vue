<script setup lang="ts">
import { useI18n } from 'vue-i18n'
import type { FirmwareServices } from '@/api/types'

defineProps<{ services: FirmwareServices }>()
const { t } = useI18n()
</script>

<template>
  <dl class="firmware-services">
    <template v-for="(status, service) in services" :key="service">
      <dt>{{ t(`sysReboot.services.${service}`) }}</dt>
      <dd>{{ t(`sysReboot.services.${status}`) }}</dd>
    </template>
  </dl>
</template>

<style scoped>
.firmware-services {
  display: grid;
  width: fit-content;
  grid-template-columns: auto auto;
  gap: 4px 16px;
  font-size: var(--fs-sm, 13px);
  text-align: start;
}
</style>
