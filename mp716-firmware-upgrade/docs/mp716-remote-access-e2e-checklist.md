# 远程管理指令联调清单（管理台 → 服务端 → Agent）

前置：**三台**对齐最新代码——`openwrt` 含 `10922d2` 及以后固件、`vpn` `dev` 含能力门控提交、`vpn_system` `hotfix/1210`。实验室路由器 **HTTPS** 上报（非仅 HTTP 遥测 / 非公网 TCP）。

## 1. 设备侧

- [ ] `uci get mp716_cloud.main.report_url` 为 `https://…/api/v1/router/report`，`enabled=1`
- [ ] `logread | grep mp716-cloud` 无持续 exchange 失败
- [ ] Web **已设管理员密码**（开 WAN SSH / WAN Web 的前置条件）
- [ ] 刷入含 `remote_access_commands` 心跳的固件后重启 Agent：`/etc/init.d/mp716-cloud-report restart`

## 2. 抓一次心跳（可选）

从 `router_report_log` 或临时抓包确认请求 JSON 含：

- `report_url`（HTTPS 完整 URL）
- `remote_access_commands: true`
- `command_ack`（数字，首轮可为 0）

## 3. 管理台下发（须单独一批）

设备详情 → **远程管理**（不要与 Wi‑Fi / VPN / 限速同批）：

| 步骤 | 操作 | 队列预期 |
|------|------|----------|
| A | 仅 `wan_ssh=1` | pending → offered → acked |
| B | 仅 `wan_management=1` | 防火墙出现 WAN HTTPS 入站 |
| C | 仅改管理密码（8–32 位） | 明文不出现在队列 payload；设备 Web/SSH 同密 |

失败用例（应 skip / rejected，不挡后续 Wi‑Fi 指令）：

- [ ] 旧固件无 `remote_access_commands`：远程管理行 **skipped**，下一批 `client_max` 仍可 offered
- [ ] TCP 上报设备：远程管理 **skipped**（remark HTTPS only）

## 4. 设备执行确认

- [ ] `uci show firewall | grep mp716_wan` / `dropbear.@dropbear[0].mp716_wan_ssh`
- [ ] 详情里 `wan_ssh_management_enabled` / `wan_management_enabled` 与实机一致
- [ ] 指令列表：远程管理行 status **已接收（3）**，`command_ack` 与下发 `command_id` 一致

## 5. 关 WAN / 回滚

- [ ] `wan_management=0`、`wan_ssh=0` 各下发一次，规则删除，**LAN SSH 仍可用**（22 / LAN）

## 6. 闭环判定与失败回传

- 管理台「已开启」必须以设备心跳 **`wan_management_enabled` / `wan_ssh_management_enabled`** 为准，并与 **`command_ack` ≥ 该批 `command_id`** 同时满足。
- 远程管理须 **单独一批** 下发（勿与 Wi‑Fi/VPN/限速混批，否则 `command_ack` 会等整批 `pending_command` 清空）。
- 同一 `pending_access_ack` 连续 **5** 次执行失败后，设备上报 **`command_rejected` + `access_apply_failed`**，云端应标失败而非永久 offered。
- 真机全路径文档状态仍为 **UNVERIFIED**，本清单通过后记入验收记录