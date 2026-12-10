import { failure } from './http'
import type { ApiResponse } from './types'

/** 云端统一管理的 VPN 写入在 Web 侧直接拒绝，不向 Agent 发配置。协议路径保持不变。 */
export function refuseCloudVpnWrite<T>(action: string): ApiResponse<T> {
  return failure(
    'FORBIDDEN',
    '智能加速由云端统一管理，本地不支持修改。',
    { action },
    'wg.cloudManagedHint',
  )
}
