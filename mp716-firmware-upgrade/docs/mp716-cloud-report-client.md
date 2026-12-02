# 云上报 C Agent（OpenWrt + WireGuard）

实现两份附件协议。常驻进程为 C；配置执行复用本工程的 ucode/libuci/ubus 模块，共用现有 WireGuard 网络、防火墙和 DNS 逻辑。

当前固件关闭云注册和配置下发。原始 TCP 和 HTTP 上报协议尚未验证服务端身份，设备不会启动云上报进程或恢复云下发状态。下文的协议流程适用于实验验证。

## 运行组成

| 文件 | 职责 |
| --- | --- |
| `agent/main.c` | procd 管理的前台进程；退出信号、单实例锁、串行调度、退避重连 |
| `agent/tcp_client.c` | 非阻塞连接、完整发送、一行一 JSON、分片/粘包、30 秒总读写超时 |
| `agent/persist.c` | 临时文件 fsync → rename → 父目录 fsync；模式 0600 |
| `cloud-report.uc` | 状态采集、WiFi、SQM/nftables、WireGuard、持久化任务重试 |
| `cloud-report-lib.uc` | 字段校验、白名单、流量计数、握手状态判定 |
| `mp716-cloud-report.init` | 启动 `/usr/sbin/mp716-cloud-agent`，由 procd 重启 |

C 通过固定 argv 调用 ucode，不把远端字段作为程序或 shell 命令。TCP 复用连接；失败按 1、2、4、8、16、32、60 秒退避。server/port 变更后立即关闭旧连接并重新上报。DNS 遵循系统 resolver 超时。

`cloud-report-loop.sh` / `cloud-report-io.sh` 保留为旧版协议联调入口。明文传输 helper 只接受本机回环地址。

## 协议与指令

- 请求保留 `IMEI`、`MAC` 大写和 `amound_start/amound_end` 原拼写；WiFi key 为 Base64。
- `status != 0`：立即重报，不执行 command，不推进成功应答序号和流量基线。
- 白名单为 ssid、key、hidden、amound_end、limitspeed、client_max、server、port、vpn_file、vpn_account、vpn_key、vpn_status。未知字段仅记录名称；已知字段类型错误则拒绝。缺失字段不变更。
- WiFi、流量、端点、限速、VPN 按组串行，与 Web 共用配置锁。完成一组保存一次，失败组保留在 `pending_command`，约 30 秒后重试；重复字段以最近值为准。
- `client_max` 写 `max_num_sta` 并清理超额关联；0 清除限制。
- `limitspeed=0` 清理本模块 SQM/nft 规则；1 仅放行 LAN 到服务器 TCP 端口，丢弃其他出网（包含已有连接）。路由器自身的上报、DNS、下载和 WG UDP 不受该转发规则限制。
- `limitspeed>1` 在实际 WAN 设备配置上下行 SQM。按 KB/s = 1024 bytes/s 转为 kbit/s；需与服务端确认单位。

## WireGuard

任一 VPN 字段触发 down → 下载/校验 → 保存 → 按有效期望值 up。显式停用先持久化，下载失败也不会自动重启 VPN。vpn_account/vpn_key 仅供展示，隧道密钥来自 conf。

下载只允许 http/https 和当前服务器主机（端口可不同），不跟随重定向，验证 TLS，限制 8 KiB 和下载时间。解析并完整校验地址、密钥和路由后，才原子替换旧 conf；不执行 PreUp/PostUp 等脚本。现有解析器支持单 Peer、域名/IPv4 Endpoint。

沿用 `mp716wgc` netifd 接口，同时提交 network/firewall。接口 UP、有 Peer、握手年龄 0–180 秒才上报 vpn_status=1。期望状态单独保存。约每 30 秒健康检查并重连，启动后保留 30 秒握手时间。Web 仅展示状态，页面没有配置/启停控件，API 拒绝写入。

## 配置与持久化

`/etc/config/mp716_cloud` 保留服务器占位配置，默认 `enabled=0`、`allow_http_fallback=0`。恢复旧配置时沿用此版本的传输门禁。后续接入使用 `main.imei` 标识，无模组设备可使用去掉冒号的大写 LAN MAC。

`/etc/mp716-cloud/state.json` 保存流量、KB 余数、期望 VPN、展示账号、限速、client_max、身份及未完成指令；`wgclient.conf` 为最后校验通过的配置。目录 0700、文件 0600，列入升级 keep 白名单。损坏的状态文件报错保留，不覆盖为零。每次采样落盘；断电保留最后完成持久化的值，尚未采样流量无法保证完整。

序号在进程启动时清零。boot_id 区分内核计数器，重复启动不重复累计本次开机流量；不足 1 KB 的增量保留余数。

Web 恢复出厂和复位键长按至少 5 秒后松开，都调用 `cloud-factory-reset.sh`，恢复管理的本地配置、凭据及 UCI defaults，保留云配置/状态。这是产品配置复位，不移除额外安装的软件。直接 `firstboot/jffs2reset`、硬件直接清空 overlay 或不保留配置刷机仍会删除这些文件；这些入口需接入同样的保留机制，或板级提供独立持久分区。本次没有修改 MTD/分区布局。

## 构建与验证

C 随 mp716-sysupgrade 包交叉编译安装，无新增 C JSON/HTTP 库。固件新增 curl、CA、resolveip、sqm-scripts、CAKE 依赖，rootfs 检查核验可执行文件。

```sh
python3 tests/agent/test_agent.py -v
python3 -m unittest tests.integration.test_native_admin_stage tests.integration.test_joint_release
npm --prefix web run typecheck
npm --prefix web test -- src/pages/advanced/WireGuardPages.spec.ts
python3 scripts/test-cloud-report-lib.py --ucode /path/to/ucode
```

最后一条运行真正的 ucode 协议测试，不使用 Python 镜像实现。镜像构建的 check-target-ucode.sh 也编译部署模块并执行该测试。

主机 TCP 模拟不能证明真实 UCI/WiFi/SQM、握手、掉线和复位恢复；仍须按附件完成实机验收。新增依赖的 8 MiB Flash 预算需完整固件构建确认。
