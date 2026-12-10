# 原生 VPN 接口与服务

1.0.20 的生产镜像提供 OpenVPN 客户端和 WireGuard 智能加速。通过 `capabilities.uc` 查询本机能力，通过 `native-routes.json` 核对 Web 接口。

## OpenVPN 客户端

| 方法 | 路径 | 用途 |
| --- | --- | --- |
| GET | `vpn/openvpn` | 读取掩码配置、运行状态及配置文件上传状态 |
| POST | `vpn/openvpn` | 校验、保存并应用设置 |
| POST | `vpn/openvpn/upload` | 校验并保存客户端配置或证书 |

客户端使用 TUN 接口 `tun-mp716`。表单模式使用 UDP 并要求 CA。文件模式接受受限的客户端指令，证书文件使用固定路径，带有 `auth-user-pass` 的配置须提供客户端凭据。保存后沿用配置任务的确认和回滚机制。

`vpn-render.uc` 从 `mp716_vpn.openvpn` 读取配置，在 `/var/run/mp716-vpn/` 生成 `openvpn.conf`、`openvpn.auth` 和 `services.json`。`/etc/init.d/mp716-vpn` 根据渲染结果注册 OpenVPN 的 procd 实例。`vpn-health.uc` 检查托管进程，认证后的 `route-up` 钩子记录实际连接，断开或重连会清除旧状态。

## 保留配置升级和配置恢复

PPTP、L2TP 和 IPsec 在当前产品中已停用。旧客户端与服务器配置可随白名单备份保留。固件启动及导入配置时，会清理标有 `mp716_managed=1` 的旧协议接口、路由和专用防火墙规则。如果原来启用了 OpenVPN，保留其转发规则并将 VPN 区域绑定到 `tun-mp716`。WireGuard、上联 PPPoE 及用户自建规则独立保留。旧协议页面的 API 返回不支持。

## WireGuard 智能加速

设备作为 WireGuard 客户端接入服务端。云管负责下发连接配置、启用及断开。Web 后台仅提供读取，旧页面发起的客户端写入请求会被拒绝。

| 方法 | 路径 | 用途 |
| --- | --- | --- |
| GET | `vpn/wireguard/client` | 读取掩码客户端配置、依赖情况及 LAN/WAN 保留网段 |
| GET | `vpn/wireguard/status` | 读取客户端连接状态、接口状态、握手、端点和收发流量 |

客户端使用 `kmod-wireguard`、`wireguard-tools` 和 netifd 的 WireGuard 协议。UCI 网络接口和防火墙区域均名为 `mp716wgc`，对端使用 `mp716_vpn_wgc_peer`。私钥存放在权限为 0600 的配置中，Web 响应掩码处理。接口运行状态和握手状态分别报告。

## 验证

`integration/ram-web/tests/vpn-profile.uc` 在目标解释器中检查旧接口拒绝、配置迁移的所有权边界、幂等性及 OpenVPN 渲染。`tests/integration/test_vpn_service.py` 使用固定版本的真实 jsonfilter 测试启停行为。两端的实际隧道互通需由测试设备另行验证。
