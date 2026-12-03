# MP716 云管实机验收

当前候选镜像关闭未认证的云上报。在隔离实验网运行以下流程，验证镜像中 C Agent、ucode、WireGuard、SQM 和持久化逻辑。实验后端只驻留设备 RAM，并复用镜像中的 WireGuard 配置下载和导入逻辑。TCP 和配置下载通过经主机密钥验证的 SSH 转发连接实验主机。实验报告使用合成标识和空凭据。复位后重新连接转发并手动启动实验进程，因此结果适用于实验恢复流程。

## 上机条件

记录候选 BIN 的 SHA-256、构建提交和目标 ucode 测试日志。核对整片 Flash `0x800000`、固件分区 `0x7b0000` 以及该镜像采用的发布容量门槛，安装后记录 `/proc/mtd`、`df -k /overlay` 和实际构建版本。保留实验机恢复入口并准备串口。恢复出厂会清除本地管理凭据和 SSH 密钥。

拓扑需要一台有线 LAN 测试机和一台从 MP716 WAN 可达的实验主机。WAN 主机提供 WireGuard UDP 对端与 `iperf3 -s`。使用临时生成的两对 WireGuard 密钥，路由器分流至专用隧道网段，例如 `10.73.229.2/32` 对 `10.73.229.1/32`，选用与 LAN/WAN 不重叠的地址。客户端配置设置 `AllowedIPs = 10.73.229.1/32`、实验 WAN 主机的 `Endpoint` 和 `PersistentKeepalive = 10`，对端 Peer 的 AllowedIPs 设置客户端隧道地址。配置文件只存于私有目录，证据只保留哈希、握手时间和字节计数。

## 启动实验台

以下 POSIX 命令在仓库的 `mp716-firmware-upgrade` 目录运行。`ROUTER` 为已验证 SSH 主机密钥的实验机，`WG_FIXTURE` 为测试客户端配置路径。

```sh
umask 077
mkdir -p build/cloud-bench
ssh -o StrictHostKeyChecking=yes "$ROUTER" 'cat /usr/share/mp716/cloud-report.uc' > build/cloud-bench/image-backend.uc
python3 scripts/cloud-agent-bench.py prepare build/cloud-bench/image-backend.uc build/cloud-bench/test-backend.uc
ssh -o StrictHostKeyChecking=yes "$ROUTER" 'umask 077; cat > /tmp/mp716-cloud-bench.uc' < build/cloud-bench/test-backend.uc
```

在实验主机的一号终端启动 fixture。用 `tee` 保存精简报告证据。

```sh
python3 scripts/cloud-agent-bench.py serve --reply build/cloud-bench/reply.json --wg-config "$WG_FIXTURE" | tee build/cloud-bench/events.jsonl
```

二号终端保持 SSH 转发，三号终端启动 Agent。Dropbear 需允许环回端口转发，设备与主机上的指定端口必须空闲。实验运行需有工作中的 WAN 接口。

```sh
ssh -NT -o StrictHostKeyChecking=yes -o ExitOnForwardFailure=yes \
  -R 127.0.0.1:19527:127.0.0.1:19527 -R 127.0.0.1:18080:127.0.0.1:18080 "$ROUTER"
```

```sh
ssh -o StrictHostKeyChecking=yes "$ROUTER" '/usr/sbin/mp716-cloud-agent --backend /usr/bin/ucode /tmp/mp716-cloud-bench.uc'
```

下面的 JSON 是单次应答。将每条应答写到 `build/cloud-bench/reply.next` 并在同目录重命名为 `reply.json`。服务器发送后删除文件并记录指令字段名。应答之间等待看到指定状态。以下计数用例仅用于空白实验机，因其会修改持久化流量。

```json
{"status":7,"nexttime":5,"command":{"amound_end":99999999}}
{"status":0,"nexttime":5,"command":{"amound_end":123456,"client_max":16,"limitspeed":0,"vpn_status":1,"vpn_file":"http://127.0.0.1:18080/wg.conf"}}
{"status":0,"nexttime":5,"command":{"limitspeed":512}}
{"status":0,"nexttime":5,"command":{"limitspeed":1}}
{"status":0,"nexttime":5,"command":{"limitspeed":0}}
{"status":0,"nexttime":5,"command":{"limitspeed":512}}
```

## 逐项判定

| 项目 | 操作和证据 |
| --- | --- |
| TCP | `events.jsonl` 出现周期报告，成功应答后 `serial_num` 递增。发 `status=7` 后下一条立即出现，序号保持且 `amound_end` 没有跳到 99999999。重新建立 SSH 转发，确认报告恢复。 |
| WireGuard 握手 | 提交配置指令，确认报告从 `vpn_status=0` 变为 1。设备上运行 `wg show mp716wgc latest-handshakes` 和 `wg show mp716wgc transfer`，保留时间戳与收发计数。`ping -I mp716wgc 10.73.229.1` 产生隧道流量。 |
| WireGuard 重连 | 在设备执行 `ifdown mp716wgc`，由 Agent 在健康检查后恢复。再次探测隧道，确认较新的握手、收发计数和报告状态 1。期间不下发配置，也不手动 `ifup`。 |
| 限速 | 在 LAN PC 对实验 WAN 地址运行 `iperf3 -c "$WAN_PEER" -t 25` 和 `iperf3 -c "$WAN_PEER" -t 25 -R`，保存无限速基线，再下发 `limitspeed=512` 后重测。SQM 上传和下载 UCI 值均应为 4194 kbit/s，`tc -s qdisc show` 应有 WAN 和 ingress CAKE 统计且计数增长，传输速率应显著低于基线并接近配置值。`limitspeed=1` 时 LAN 发往 WAN 的 iperf 应不可达，TCP 上报继续，`nft list table inet mp716_cloud_limit` 应有转发规则。`limitspeed=0` 后确认新流恢复且规则清除。环回 fixture 无法验证真实远端服务器放行。 |
| 断电 | 将 `limitspeed` 设回 512，保持 WG 启用。产生真实 WAN 流量并等待成功报告，采集下方快照后物理断电。恢复电源后先读取快照，再恢复实验 SSH 转发、RAM 后端和 Agent。确认 boot ID 改变，配置哈希/数值保留，累计流量 ≥ 断电前落盘值，首次序号为 0，WG 与限速重建。 |
| 恢复出厂 | 先用 Web 设置一个可区分的本地主机名，再保存快照。停止手动启动的实验 Agent，再通过 Web 恢复出厂，观察主机名是否回到默认值。用串口或可信本地通道确认新 SSH 主机密钥和管理地址，再读取快照。检查与断电相同的持久化数据和重建结果。若要将物理长按计入验收，需先验证该板的 GPIO reset 键事件。 |

快照只输出允许核对的跟踪字段和文件哈希。重启后先采样，避免把 Agent 的后续写入误认为恢复前已有数据。

```sh
cat /proc/sys/kernel/random/boot_id
sha256sum /etc/config/mp716_cloud /etc/mp716-cloud/wgclient.conf
for field in amound_start amound_end traffic_remainder vpn_status limitspeed client_max serial_num; do
  printf '%s=' "$field"
  jsonfilter -i /etc/mp716-cloud/state.json -e "@.$field"
done
uci -q get system.@system[0].hostname
uci -q get sqm.mp716_wan.upload
uci -q get sqm.mp716_wan.download
df -k /overlay
```

验收记录标明运行的镜像哈希、每步环境和实测值。停止实验 Agent 和端口转发，按实验机基线恢复测试状态。清理临时密钥和设备上的测试后端。
