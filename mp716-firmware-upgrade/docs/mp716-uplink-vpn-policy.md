# 上行口与 VPN Web 策略（固件）

## 1. Type-C / USB / 有线联网一致

| 上行 | 接口 | 度量 |
|------|------|------|
| 有线 WAN | `network.wan`（`eth0.2`） | metric 10 |
| Type-C / USB 网卡或 RNDIS | `network.wan_usb`（热插拔绑定 `usb*`/`eth1+` 等） | metric 20 |

二者均为 DHCP，并加入 firewall `wan` 区，NAT/转发策略与有线相同。热插拔：`/etc/hotplug.d/net/40-mp716-uplink` → `mp716-uplink.sh`。

## 2–3. Web 仅显示 VPN 状态，不可改启停

`vpn.uc`：

- `GET vpn/wireguard/client|status` → 仅状态（`enabled` / `connected` / 握手与收发等）+ `webCanToggle:false`
- `POST` 一律 `FORBIDDEN`（启停与配置仅云端 `vpn_file` / `vpn_status`）

## 4. 启用后断线自动重连

装有 C Agent 时，由 `mp716-cloud-agent` 调度 `cloud-report.uc health`，约每 30 秒依据接口和近期握手检查云管 VPN 并串行重连；`wg-reconnect.uc` 不再另行修改配置，避免两套恢复逻辑竞争。无 C Agent 的旧镜像保留原 `admin-tick` 路径。详见 [云上报 C Agent](mp716-cloud-report-client.md)。
