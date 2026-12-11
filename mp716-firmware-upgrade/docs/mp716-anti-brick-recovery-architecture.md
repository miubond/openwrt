# MP716 全链路防变砖与设备自动恢复 — 架构设计

> 状态：**设计 + 首期 Supervisor 骨架**（2026-12-11）  
> 原则：**复用 OpenWrt procd/ubus/UCI/Failsafe**；不扩分区、不盖 Bootloader/Config/Factory。  
> 验收：**未实机故障注入前不得标 PASS**；在线生产设备禁止自动刷写。

## 0. 与现有文档关系

| 文档 | 内容 |
|------|------|
| [mp716-implemented-architecture.md](mp716-implemented-architecture.md) | 当前 Native API / config-task 总览 |
| [recovery-plan.md](recovery-plan.md) | 单分区 Flash：**无自动回滚旧固件**，仅严格校验 + 人工 recover |
| [mp716-cloud-report-client.md](mp716-cloud-report-client.md) | Agent 心跳、计费/VPN 恢复、`cmd_health` |
| [mp716-firstboot-acceptance.md](mp716-firstboot-acceptance.md) | 首启验收清单（**UNVERIFIED 模板**） |
| [mp716-uboot-recovery.md](mp716-uboot-recovery.md) | TTL/TFTP（**UNVERIFIED**） |
| [mp716-bidirectional-migration-program.md](mp716-bidirectional-migration-program.md) | 014 ↔ 自研、factory_recovery |

## 1. 目标与成功标准（对照规范 §1）

**生产升级成功** ≠ `Linux started`。最低管理面验收（实验室门禁可自动化）：

1. **身份保持**：Factory Device ID、MAC 档案、流量账本文件、VPN/limitspeed 状态机与云端一致策略。
2. **LAN 管理**：约定网段可达（实验室 `192.168.199.0/24`；Failsafe 候选 `192.168.1.1/24` 需按键验证）。
3. **Web**：静态资源 200 + Native API 登录可用（或明确进入 SAFE_MODE 且应急路径可用）。
4. **SSH**：LAN 监听、非空 root/网页密码策略、**不**默认 WAN SSH。
5. **DHCP/DNS**：LAN 客户端可获址；dnsmasq 异常可恢复。
6. **WAN**：区分「链路/配置故障」与「上游不可达」；计费 `limitspeed=1` 时转发受限但管理上报可继续。
7. **升级后**：`firmware-boot-confirm` + 设备状态 `SUCCESS`（非仅 `VERIFIED`）。

## 2. 分层架构

```mermaid
flowchart TB
  subgraph hw [硬件层 — 不修改分区表]
    UBoot[原厂 U-Boot]
    MTD[firmware / config / factory]
    Btn[RESET 按键]
  end

  subgraph squash [SquashFS 固化能力]
    FB[uci-defaults 首启链]
    RS[Recovery Supervisor]
    FT[firmware-job + mp716-sysupgrade]
    CT[admin-state config-task 回滚]
    WR[wifi-recover.sh]
    VPNH[vpn-health / wg-health / wg-reconnect]
    Agent[mp716-cloud-agent + cloud-report.uc]
    Tick[admin-tick 5s]
  end

  subgraph fw [OpenWrt 原生]
    procd[procd / init.d]
    failsafe[button-failsafe + diag.sh]
    ubus[ubus + rpcd]
  end

  Btn --> failsafe
  UBoot --> squash
  Tick --> RS
  Tick --> CT
  Tick --> FT
  RS --> procd
  CT --> procd
  Agent --> VPNH
  Agent --> CT
  failsafe -->|应急 IP| LAN_ONLY[仅 LAN 管理]
```

| 层级 | 职责 | 变砖时仍能工作？ |
|------|------|------------------|
| U-Boot + 串口/TFTP | 内核/根文件系统损坏后写 `firmware` | **是**（须 **UNVERIFIED** 演练记录） |
| Failsafe + 按键 | 无 overlay / 轻量恢复 | **部分**（`cloud-reset-button` 已接 `set_state failsafe`） |
| Recovery Supervisor | 软故障探测 + 有限服务重启 | **是**（不依赖 Vue） |
| config-task 回滚 | 配置失联自动恢复 | **是**（worker + 快照在 `/etc/mp716-admin`） |
| factory_recovery | 回原厂 014 签名包 | **自研栈运行时**（apply **UNVERIFIED**） |
| FakeMTD recover | 开发机人工 recover | 仅 `--backend fake` |

## 3. 现有实现映射（§3–§14）

图例：**已实现** / **部分** / **缺失** / **UNVERIFIED**

### §3 首次启动保护

| 检查项 | 实现位置 | 状态 |
|--------|----------|------|
| uci-defaults 幂等链 | `98-mp716-admin`、`94/95/97/99-mp716-*`、`98-mp716-014-migration`（stage.py） | **部分** — 缺统一 `mp716-firstboot` 编排与单测 |
| 014 迁移不全量继承 overlay | `stock-014-migration.uc`、`79_mp716_upgrade_config` | **已实现**（集成测试 `test_stock_migration*.py`） |
| 认证 bootstrap | `auth-bootstrap.uc`、014 migration rpcd | **已实现** |
| Agent/VPN 晚于基础网络 | `99-mp716-cloud-report`、`cloud-report.uc` `boot_restore` | **部分** — 首启顺序靠 init 顺序，无集中门禁 |
| 外部云不可用不无限重启 | Agent 退避 `main.c`；health 30s | **部分** — 需与 RS 整机重启策略对齐 |

**待办**：`mp716-firstboot.uc`（或 shell）串联检查表 + 写 `/var/run/mp716-firstboot.json`（tmpfs），幂等标记 `/etc/mp716-admin/firstboot.done`。

### §4 应急管理模式

| 能力 | 实现 | 状态 |
|------|------|------|
| 按键 Failsafe | `cloud-reset-button` → `diag.sh set_state failsafe` | **部分** — 未记录 192.168.1.1 + 网口实机 |
| 长按恢复出厂（保留云策略） | `cloud-factory-reset.sh`、`cloud-reset-button` | **已实现**（`test_cloud_reset.py`） |
| 应急 Web | 无独立静态恢复站 | **缺失** |
| 应急 SSH 授权 | `95-mp716-ssh-lan`；无匿名 root | **已实现**原则 |
| WAN 管理默认关 | 云指令 + `httpd.uc` 策略 | **已实现** |

### §5–§6 服务自恢复 / Web·SSH

| 组件 | 实现 | 状态 |
|------|------|------|
| procd 服务列表探测 | `system_service_health`（ntp/logd） | **部分** — 未覆盖 uhttpd/dropbear/dnsmasq/netifd |
| WiFi beacon 恢复 | `wifi-recover.sh` + 集成测试 | **已实现**（有限重试） |
| VPN 健康 | `vpn-health.uc`、`wg-health.uc`、`wg-reconnect.uc` | **已实现** |
| Agent health 调度 | `cloud-report.uc` `cmd_health` | **已实现**（与 config-task 锁共用 `acquire()`） |
| **Recovery Supervisor** | `recovery-supervisor.uc` + `admin-tick` | **首期** — 探测 + 有限 restart |
| Web/SSH 业务探测 | RS 内 HTTP loopback + dropbear 监听 | **首期** — 须故障注入验证 |

**原则**：RS 与 `cmd_health` **不重复**改 VPN；RS 只管基础设施（uhttpd、dropbear、dnsmasq、rpcd）。

### §7 配置事务与回滚

| 步骤 | 实现 | 状态 |
|------|------|------|
| 快照 + 全局锁 | `admin-state.uc` `acquire` / `extraSnapshots` | **已实现** |
| 异步 worker apply | `apply-task.uc` + `tick()` | **已实现** |
| 超时/失败 rollback | `rollback()`、`expire()` | **已实现**（`tests/*apply*`） |
| 断电后 failed 任务可重试 | `failed` 状态保留快照 | **已实现** |
| 管理链路确认后 commit | 浏览器 `config-task/confirm` | **部分** — 无独立「ping 管理面」确认 |
| 计费断网策略 | `limitspeed` / `cloud-report` | **已实现** — 回滚不得误清策略（需注入测试） |

### §8 WAN / VPN 保护

| 项 | 实现 | 状态 |
|----|------|------|
| WAN 观测字段上报 | `cloud-report-lib` / 文档 §TCP 心跳 | **已实现** |
| VPN 默认路由 vs Agent | `vpn_connected`、limitspeed 协调 | **部分** — 需注入「全隧道」场景 |
| 禁止关防火墙修 WAN 管理 | 代码无此类捷径 | **符合** |
| WAN Web/SSH 默认关 | 云指令门禁 + 密码检查 | **已实现** |

### §9 存储与内存

| 项 | 实现 | 状态 |
|----|------|------|
| 升级前容量 | `firmware_capacity_check`（MemAvailable + staging） | **已实现** |
| Overlay 余量展示 | `admin.uc` dashboard `root.avail` | **已实现** |
| RS 监控 overlay/RAM | `recovery-supervisor.uc` | **首期** |
| 快照容量上限 | config 任务单份快照 | **部分** — 无环形「最后有效配置」库 |
| 禁止 Flash 心跳 | RS 状态写 `/tmp` | **符合** |

### §10 升级互斥

| 项 | 实现 | 状态 |
|----|------|------|
| 固件任务锁 | `firmware-job.uc` `with_job_lock` / `firmware_job_busy` | **已实现** |
| 升级中禁重启/恢复出厂 | `system-admin.uc` `start_system_action` | **已实现** |
| 升级中禁定时重启 | `tick_system` 检查 `firmware_job_busy` | **已实现** |
| RS 升级期暂停修复 | `recovery-supervisor.uc` | **首期** |
| 看门狗 / sysupgrade 环境 | `mp716-sysupgrade`、boot-confirm | **部分** — 硬件 WDT **UNVERIFIED** |

### §11 U-Boot 救砖

见 [mp716-uboot-recovery.md](mp716-uboot-recovery.md)、Skill `mp716-ssh-restore-stock-014`。**全部 UNVERIFIED** 直至串口/TFTP 日志归档。

### §12 Agent 业务恢复

| 项 | 实现 | 状态 |
|----|------|------|
| DeviceID / 流量持久化 | Factory 分区 + `cloud-report` state 目录 | **已实现** |
| 恢复出厂保留策略 | `cloud-factory-reset.sh` 白名单 | **已实现** |
| limitspeed 未知时受限转发 | 云端 + `reconcile_limitspeed` | **部分** — 需 RS 与 boot_state 联动 |

### §13 云端状态上报（扩展字段）

规范字段与建议来源：

| 字段 | 来源（计划） | 现状 |
|------|----------------|------|
| `system_health` | RS 聚合状态 | **缺失上报** — RS 本地 JSON 已有 |
| `boot_state` | RS `BOOTING`→`HEALTHY` | **缺失** |
| `web_healthy` / `auth_healthy` / `ssh_healthy` | RS 探测 | **缺失上报** |
| `lan_healthy` / `wan_healthy` | ubus network + RS | **部分**（WAN 已有旧字段） |
| `overlay_available_kb` / `memory_available_kb` | RS 读取 | **缺失上报** |
| `recovery_mode` / `last_recovery_reason` | RS | **缺失上报** |
| `config_rollback_pending` | `blocking_pending()` / failed task | **缺失上报** |

**实现路径**：在 `cloud-report.uc` 上报组装处 `import { recovery_telemetry }` 合并；服务端 / Vue 设备详情同步 **另开协议版本**（避免旧服务端显示「假正常」：未上报则 **omit**，不得默认 true）。

### §14 统一状态机

```
BOOTING → INITIALIZING → CHECKING → HEALTHY | DEGRADED
                              ↓
                    SAFE_MODE（Failsafe）
                    RECOVERY_REQUIRED（多次修复失败）
                    UPGRADING（firmware_job_busy）
```

实现：`recovery-supervisor.uc` 常量 + `derive_operational_state()`。固件设备状态（`READY/SUCCESS/FAILED`）与运维状态 **并行**，由 `firmware_boot_result()` 参与 `UPGRADING` 判定。

## 4. Recovery Supervisor 行为（首期）

**调度**：`mp716-admin` 每 5s 执行 `admin-tick.uc` → `recovery_supervisor_tick()`（在 `firmware_job_tick` 之后）。

**暂停条件**：

- `firmware_job_busy()` → 状态强制 `UPGRADING`，**不**重启服务、不修 VPN。
- `blocking_pending()` 且 `phase==applying` → 不抢 config-task 锁。

**探测（业务级，非仅 pid）**：

- Web：uhttpd 运行 + `/www/index.html` + loopback GET `/cgi-bin/mp716/system/firmware`（带超时）。
- Auth：`rpcd` + `web_login_password_set`。
- SSH：`dropbear` 监听 LAN 地址（不开启 WAN）。
- LAN：`network.interface.lan` up。
- dnsmasq：ubus `service list` + 可选 `dhcp` 租约探测（后期）。

**修复（有界）**：

- 每服务每 boot 最多 **3** 次 restart，退避 30s → 60s → 120s。
- 使用 `/etc/init.d/<name> restart`，记录 `/var/log/mp716-recovery.log`（轮转由 logd 负责）。
- **禁止**整机 reboot（除已有 schedule / 用户操作）。

**输出**：

- `/tmp/mp716-recovery/state.json`（tmpfs，供 API / 云上报读取）。
- `GET system/recovery/status`（Native API，实验室可见）。

## 5. 故障注入与交付物（§15–§16）

| 交付物 | 路径 | 状态 |
|--------|------|------|
| 架构设计 | 本文 | **当前** |
| Recovery Supervisor 源码 | `integration/ram-web/recovery-supervisor.uc` | **首期** |
| 配置回滚 | `admin-state.uc` / `apply-task.uc` | **已有** |
| 应急模式 | Failsafe + 按键 | **部分** |
| 故障注入脚本 | `scripts/recovery-fault-injection/README.md` + 扩展现有 `tests/fault-injection/` | **计划** |
| 固件体积/内存报告 | CI `check-native-rootfs.sh` + 待增 RS 体积条目 | **部分** |
| 生产验收报告 | `migration-acceptance-report.py` 扩展 health 段 | **部分** |

实验室执行顺序建议：

1. 软故障（kill uhttpd、损坏单个静态文件、错误 LAN IP）→ RS + config-task。  
2. 升级互斥（升级中 reboot API 409）→ 已有逻辑。  
3. Failsafe 按键 → 记录 IP/网口。  
4. 破坏性 Flash / 断电 → **最后**，且仅备份齐全时。

## 6. 实施路线图（避免重复开发）

| 阶段 | 内容 | 依赖 |
|------|------|------|
| **P0** | RS 探测 + API + admin-tick；云上报合并 `recovery_telemetry` | 实机 SSH |
| **P0** | factory_recovery apply 闭环验收 | 自研固件 + 签名包 |
| **P1** | `mp716-firstboot` 编排 + 首启自动化 | P0 健康字段 |
| **P1** | 应急静态页 `/www/recovery/`（仅 LAN、受限 API） | Failsafe 验证 |
| **P1** | config-task「管理面确认」探针（loopback 登录） | RS web probe 复用 |
| **P2** | 故障注入套件 + 验收报告模板 | 实验室刷写授权 |
| **P2** | U-Boot TTL/TFTP 日志与 **`UNVERIFIED` 清除** | 串口 |
| **P3** | 服务端 + Vue 设备详情 health UI | 协议版本 |

## 7. 明确不做

- 自动在线生产设备刷写 / 远程 factory_recovery（无二次确认）。
- 单分区 Flash **升级失败自动写回旧固件**（见 recovery-plan.md）。
- 为修 WAN 管理关闭防火墙或空 root。
- 高频 SPI 写入健康快照。

---

**变更记录**

- 2026-12-11：初版；对照仓库现状与 RS 骨架。