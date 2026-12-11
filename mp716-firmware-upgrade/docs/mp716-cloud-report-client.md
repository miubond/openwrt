# 云上报 C Agent（OpenWrt + WireGuard）

实现两份附件协议。常驻进程为 C；配置执行复用本工程的 ucode/libuci/ubus 模块，共用现有 WireGuard 网络、防火墙和 DNS 逻辑。

新装和旧配置恢复后都需要由管理员配置 `main.report_url` 并启用。HTTPS 使用 `/api/v1/router/report` 完整上报和接收配置。HTTP 使用独立的 `/api/v1/router/telemetry` 更新设备在线快照。此 HTTP 入口需要服务端部署并显式启用，仅供受控网络使用。可信局域网可显式开启兼容 TCP 9527 上报和接收配置。

## 运行组成

| 文件 | 职责 |
| --- | --- |
| `agent/main.c` | procd 管理的前台进程，负责单实例运行、串行调度、触发上报和退避重连 |
| `agent/tcp_client.c` | TCP 单行 JSON 交换、分片与粘包、总读写超时 |
| `agent/persist.c` | 临时文件 fsync → rename → 父目录 fsync；模式 0600 |
| `agent/imei.c` | 对指定 USB 模组串口执行有超时的 IMEI 查询，退出时恢复串口参数 |
| `cloud-report.uc` | 状态采集、WiFi、SQM/nftables、WireGuard、持久化任务重试 |
| `cloud-report-lib.uc` | 字段校验、白名单、流量计数、握手状态判定 |
| `cloud-https.uc` | HTTPS 上报、WireGuard 配置下载和独立 HTTP 遥测的总超时、响应大小与重定向控制 |
| `modem-imei.uc` | 识别 QMI 控制接口、查询 IMEI 和调用指定 AT 端口 |
| `mp716-cloud-report.init` | 启动 `/usr/sbin/mp716-cloud-agent`，由 procd 重启 |

C 通过固定 argv 调用 ucode。正式 HTTP 与 HTTPS 都由 `exchange` 子命令完成。请求失败按 1、2、4、8、16、32、60 秒退避。HTTP 遥测只发送状态字段，回执里的配置指令被丢弃；设备侧不运行云指令或旧的待应用任务。服务端遥测入口保持待下发队列、WireGuard 配置和计费数据的独立处理。

`cloud-report-loop.sh` 是旧的 Agent 启动入口。`cloud-report-io.sh` 只用于本机回环协议联调。

## 触发上报

启用云上报后，Agent 启动时立即尝试上报，此后遵循服务端的 `nexttime`。WAN 链路和地址事件、防火墙、uhttpd、Dropbear 的 UCI 配置变更事件，以及匹配的蜂窝模组设备出现时，固件会唤醒 Agent。上报依赖可用的上联和有效的 Factory Device ID。未取得有效模组 IMEI 时仍发送心跳。

TCP 周期上报本身承担心跳。每轮新建连接，发一行 JSON，读取一行应答后关闭连接。连接与应答各有 30 秒超时，传输失败走退避重试。服务端用最近一次上报时间判定在线，连续错过三个上报周期后显示离线。`nexttime=60` 时，对应 180 秒无上报超时。

通过 SSH 登录路由器后，可以手动触发一次上报。

```sh
/etc/init.d/mp716-cloud-report report_now
```

该命令需要 Agent 服务正在运行。命令成功表示触发请求已排队。正在处理的上报继续完成，期间重复触发会合并成一次待处理请求。可在后台按 Device ID 核对「最近上报」时间。

## 协议与指令

- `DeviceID` 使用 Factory 分区偏移 `0x04` 的出厂 MAC，格式为 12 位大写十六进制，不带冒号。`MAC` 是 LAN MAC。`IMEI` 是通过 Luhn 校验的 15 位模组 IMEI，未取得时填空字符串。TCP 的 `key`、`vpn_account`、`vpn_key` 固定为空字符串。服务端收到空值时保留已保存凭证。HTTPS 原有凭证策略见设备的 `vpn_only` 和 `report_wifi_key` 配置。
- `device_model` 上报 `MP716`。`firmware_version` 读取当前固件标识，`agent_version` 来自运行的 Agent 二进制。`client_max` 读 UCI `max_num_sta`；**未写入 UCI 时上报 `32`**，与 Web「基础设置 → 最大用户数」默认展示一致（并非 hostapd 无限制）。显式 `0`/删除 UCI 后云端下发 `client_max: 0` 表示取消条目。`conn_cnt` 优先用 `hostapd.*.get_clients` 统计。没有启用的 AP 时省略 `client_max`。未携带的版本字段保留服务端上次观测值。
- TCP 和 HTTPS 从运行接口读取 `vpn_ipaddr`。HTTPS 还保留带前缀的兼容字段 `tunnel_runtime_address`。读取不到运行地址时这两个字段为空。
- `status != 0` 时按回执 `nexttime` 重试，不执行 command，也不推进成功应答序号和流量基线。`nexttime=0` 表示立即重试。
- 白名单为 ssid、key、hidden、amound_end、limitspeed、client_max、server、port、vpn_file、vpn_account、vpn_key、vpn_status、wan_management、wan_ssh、admin_password_hash。未知字段仅记录名称；已知字段类型错误则拒绝。缺失字段不变更。
- HTTPS 完整上报携带 `remote_access_commands: true`，服务端据此单独下发 `wan_management` / `wan_ssh` / `admin_password_hash`。未声明能力的旧固件会跳过远程管理行，其余 Wi‑Fi/VPN 指令照常排队。
- 远程管理指令只在允许管理指令的 HTTPS 通道执行。TCP 或 `vpn_only` 设备收到这类指令时通过 `command_rejected` + `command_reject_reason` 拒绝该批次。出厂默认关闭 WAN 管理，恢复出厂或设备身份变更后关闭由指令打开的 WAN 访问。
  - `wan_management`：1 仅放行 uhttpd 的通配 HTTPS 监听端口。若镜像尚未配置 `listen_https`，Agent 会生成自签证书并添加 `0.0.0.0:443`。同一端口同时用于 HTTP、或 Web 管理员密码未设置时，设备拒绝开放。0 删除云端管理规则。两种操作均移除原厂 014 迁移的 HTTP 放行例外，重载后核对规则和管理状态。远程管理指令在全部子任务成功前**不推进** `command_ack`，心跳里可看到 `command_ack` 小于服务端 `command_id`。
  - `wan_ssh`：1 让 dropbear 监听所有地址并新增规则 `mp716_wan_ssh` 放行 SSH 端口；0 恢复仅 LAN 监听并删除规则。LAN SSH 始终可用。root 没有密码时拒绝开放。`dropbear.<主实例>.mp716_wan_ssh=1` 记录该选择，保留配置升级后 `95-mp716-ssh-lan` 不会改回仅 LAN。
  - `admin_password_hash`：SHA-512 crypt 哈希（`$6$…`），同时设置 Web 管理员与 SSH root 密码。设备预检并暂存原凭据，更新失败或 rpcd 重启失败时恢复原凭据，成功后旧 Web 会话失效。
  - 同一批次同时改密码和开放 WAN 时先改密码。整批操作完成并通过状态复核后才发送回执，未完成的操作保留待重试。
- HTTPS 和可信网络 TCP 的 Wi-Fi、流量、限速、VPN 指令按组串行，与 Web 共用配置锁。完成一组保存一次，失败组保留在 `pending_command`，约 30 秒后重试。
- 支持改址的 Agent 在 HTTPS 心跳中携带当前 `report_url`。后台「下发指令」提交修改过的 `server` 或 `port`，云端合成目标 `command.report_url`，并保留 `https://…/api/v1/router/report` 路径。旧版 `server` 和 `port` 应答保持原有兼容行为。
- TCP 默认保持原回执行为。服务端支持 `command_id` 时，可在受控网络显式设置 `main.tcp_command_ack=1`，复用 HTTPS 已有的端点绑定回执机制。普通回执确认指令由 Agent 持久化接管。断网及恢复联网在核对实际防火墙规则后推进回执。
- `client_max` 写 `max_num_sta` 并清理超额关联；0 清除限制。
- `limitspeed=0` 清理本模块的 SQM 和 nftables 规则。`limitspeed=1` 拦截 LAN 终端转发到外网的流量，包含已有连接。LAN 本地访问和路由器自身的上报、DNS、下载及 WireGuard UDP 继续可用。
- `limitspeed>1` 在实际 WAN 设备配置上下行 SQM。按 KB/s = 1024 bytes/s 转为 kbit/s；需与服务端确认单位。

TCP 和 HTTPS 完整心跳携带 WAN 观测字段。`wan_ipaddr` 优先取当前 WAN IPv4，其次取 IPv6，无地址时为空字符串。Web 和 SSH 管理开关独立上报，读不到对应配置时省略字段。Web 端口取自 uhttpd 监听配置与 WAN 入站放行规则的交集，同时开放 HTTP、HTTPS 时优先 HTTPS。`wan_management_endpoints` 保存协议与端口对，兼容字段为 `wan_management_protocol`、`wan_management_port` 和 `wan_management_ports`。后台根据地址与端口生成管理 URL，IPv6 使用方括号。这些字段表示配置，公网可达性需要独立验证。

`vpn_status` 沿用原始协议的启用定义，0 为未启用，1 为已启用。`vpn_iface_up` 表示接口是否启动，`vpn_last_handshake` 是最近握手的 Unix 秒，`vpn_probe_state` 表示隧道对端探测结果。`vpn_connected=1` 要求接口已启动、180 秒内握手且通过隧道对端探测。只有握手或对端未响应探测时，省略 `vpn_connected`，后者标为 `vpn_state=error`。对端可达仅说明该探测路径可用。`vpn_state` 还支持 `disabled`、`connecting`、`connected`、`reconnecting`、`disconnected` 和 `unknown`。`vpn_protocol` 当前为 `wireguard`。

## WireGuard

更新 WireGuard 时，Agent 先下载并完整校验新配置，再更新接口与防火墙。下载或校验失败时，现有隧道继续运行。应用或配置文件保存失败时，Agent 尝试恢复更新前的接口配置。显式停用仍会立即关闭隧道，并先保存停用状态。`vpn_account` 和 `vpn_key` 仅供展示，隧道密钥来自 WireGuard 配置文件。

配置下载使用 HTTPS，默认允许当前上报主机。管理员可用 `main.wg_download_host` 指定下载主机。云端 `RouterReport.PublicBaseURL` 必须配置为持有匹配且可信证书的 HTTPS 地址。下载校验 TLS 和主机名，限制 16 KiB 与总下载时间。现有解析器支持单 Peer、域名或 IPv4 Endpoint。

当设备配置了 `main.secret`（与服务端 `RouterReport.SharedSecret` 一致）时，下载请求会附带 `X-Router-Secret` 头；响应体须为 **WGENC1** 加密格式：`WGENC1:` + Base64(`nonce[12] || tag[16] || ciphertext`)，密钥为 `SHA256(secret)` 的 AES-256-GCM，空 AAD。未配置 `main.secret` 时仍接受明文以 `[Interface]` 开头的标准 `.conf`（仅建议实验室使用）。服务端加密工具见 `scripts/wgenc_encrypt.py`。

沿用 `mp716wgc` netifd 接口，同时提交 network/firewall。Agent 从应用后的配置读取启用状态。约每 30 秒健康检查并重连，启动后保留 30 秒握手时间。Web 展示配置与运行状态，API 拒绝本地修改。

## 配置与持久化

新建的 `/etc/config/mp716_cloud` 默认 `enabled=1`，`report_url` 为 `https://vpn.x.cloudlink.hk/api/v1/router/report`，`tcp_command_ack=0`。应用已有配置的设备沿用已保存的 UCI。若 `main.secret` 为空，初始化脚本从 `/etc/mp716-upgrade/router-report.secret` 导入独立部署的共享密钥。文件权限为 0600。

### 设置上报地址

后台可在设备首次上报 `report_url` 之后修改上报地址和端口。目标需使用有效的 HTTPS 证书，并由同一云端指令队列处理。云端将新增入口登记到 `RouterReport.MigrationTargets`，值为完整的 HTTPS 上报 URL 列表。改用其他域名时，设备配置还需预先登记 `mp716_cloud.main.report_migration_url`，可使用 UCI 列表登记多个完整 URL。

设备先向目标提交 `endpoint_check`。目标验证设备身份和待确认的指令编号后原样回传编号。探测请求体只携带身份、目标 URL 和编号，不计入流量或在线记录。设备写入新地址后，从新端点上报并确认该指令。探测或保存失败时，设备继续向原地址上报，指令记录显示「切换失败」，可在修正地址后再次下发。

通过路由器 LAN SSH 执行以下命令。`report_url` 填完整的上报 URL，包括接口路径。以下使用当前项目的 HTTPS 上报入口：

```sh
uci set mp716_cloud.main.report_url='https://vpn.x.cloudlink.hk/api/v1/router/report'
uci set mp716_cloud.main.enabled='1'
uci commit mp716_cloud
/etc/init.d/mp716-cloud-report enable
/etc/init.d/mp716-cloud-report restart
/etc/init.d/mp716-cloud-report report_now
```

启用后在平台按整机 Device ID 核对最近上报时间和回执。若仅更换地址，确认目标入口和认证设置已就绪后执行同一组命令。

Agent 从只读 Factory 分区获取整机 Device ID，仅从模组获取 IMEI。服务端须支持以 Device ID 识别空 IMEI 心跳。

对 3CF6 的原厂 014 Flash 备份做离线核对发现，`huayi_dial4gcontrol` 根据 USB 模组型号选择 AT 口，并在初始化时清空 IMEI。`huayi_dial4g` 包含 `AT+CGSN` 和 `huayi_cmd set modem imei`，网页的 `cgi_modem.cgi` 分别识别 `imei` 和 `device_sn`。3CF6 的原厂配置归档包含 `huayi_modem`，其中没有 IMEI 字段。旧原厂云客户端的二进制中可见 `SN`、`MAC` 和 `Key` 等协议字段，`SN` 的实际来源仍待运行时核对。

- 只识别出一个绑定 `qmi_wwan` 的 `/dev/cdc-wdmN` 时，使用 `uqmi --get-imei`。多个 QMI 模组同时连接时，通过 `main.imei_qmi_device` 选择控制设备。
- 使用 AT 模组时，通过 `main.imei_at_port` 指定其实际 AT 口，例如 `/dev/ttyUSB2` 或 `/dev/ttyACM0`。只设置一种设备选择项。查询优先用 `AT+CGSN=1`，由模组明确返回不支持时再尝试 `AT+CGSN`。
- 在路由器 SSH 上执行 `ucode /usr/share/mp716/cloud-report.uc modem-imei` 可直接核对从模组读取的 IMEI。退出码 1 表示本次没有取得有效结果。该命令可在上报禁用时运行。

- 使用 HTTP 时，在服务端应用 `add_router_factory_identity.sql`、部署 `/api/v1/router/telemetry` 并启用 `RouterReport.AllowPlaintextTelemetry`。设备设置 `main.report_url` 为对应 HTTP URL。首次携带 Device ID 和有效 IMEI 的上报会创建未绑定客户的设备档案。HTTP 中的 IMEI 作为观测值展示。Wi-Fi 密码、VPN 账号及密钥和 `X-Router-Secret` 均不会随 HTTP 发送。该模式更新在线状态和设备快照，配置下发、客户绑定和计费沿用既有安全通道。
- 使用 HTTPS 时，设置 `main.report_url` 为对应 `/api/v1/router/report` URL。服务器证书需匹配域名。若服务端配置了 `RouterReport.SharedSecret`，在设备侧设置 `main.secret`。只有内置严格握手验证的固件才会启用该模式。
- 使用可信网络 TCP 时，设置 `main.report_url`，例如 `tcp://192.168.199.10:9527`，并设置 `main.allow_trusted_tcp=1`。省略端口时使用 9527。仅允许私有 IPv4 或回环地址，服务端须开启 TCP 网关。TCP 应答依赖链路隔离，上报会省去 Wi-Fi 密码和 VPN 账号凭据。公网或无法隔离的网络使用 HTTPS。

`/etc/mp716-cloud/state.json` 保存流量、KB 余数、期望 VPN、展示账号、限速、client_max、身份及未完成指令；`wgclient.conf` 为最后校验通过的配置。目录 0700、文件 0600，列入升级 keep 白名单。损坏的状态文件报错保留，不覆盖为零。每次采样落盘；断电保留最后完成持久化的值，尚未采样流量无法保证完整。

TCP 和 HTTPS 共用本地累计流量和持久化序号，普通 Agent 重启沿用已保存值。服务端按同一设备档案锁定并更新累计流量，以已处理的累计高水位去重。累计流量以网卡和接口编号为采样基线，不足 1 KB 的增量保留余数。上联切换时重新采样，尚未采集的流量无法补计。更换蜂窝模组后继续使用原整机身份。

### 发布与验收状态

先迁移服务端数据库并部署兼容旧报文的接收逻辑，再部署新版 Agent。新版 TCP 真机报文、服务端应答、管理配置事件及跨通道计费实测为 **UNVERIFIED**。

Web 恢复出厂和复位键长按至少 5 秒后松开，都调用 `cloud-factory-reset.sh`，恢复管理的本地配置、凭据及 UCI defaults，保留云配置/状态。这是产品配置复位，不移除额外安装的软件。直接 `firstboot/jffs2reset`、硬件直接清空 overlay 或不保留配置刷机仍会删除这些文件；这些入口需接入同样的保留机制，或板级提供独立持久分区。本次没有修改 MTD/分区布局。

## 构建与验证

C 随 mp716-sysupgrade 包交叉编译安装。WireGuard 配置下载使用固件内的 ucode uclient 与 uloop 模块，HTTPS 用系统 CA 证书校验。rootfs 检查核验实际交付的模块、CA 证书、resolveip 和 SQM 入口。

```sh
python3 tests/agent/test_agent.py -v
python3 -m unittest tests.integration.test_native_admin_stage tests.integration.test_joint_release
npm --prefix web run typecheck
npm --prefix web test -- src/pages/advanced/WireGuardPages.spec.ts
python3 scripts/test-cloud-report-lib.py --ucode /path/to/ucode
```

最后一条运行真正的 ucode 协议测试，不使用 Python 镜像实现。镜像构建的 check-target-ucode.sh 也编译部署模块并执行该测试。

主机 TCP 模拟不能证明真实 UCI/WiFi/SQM、握手、掉线和复位恢复；仍须按附件完成实机验收。新增依赖的 8 MiB Flash 预算需完整固件构建确认。
