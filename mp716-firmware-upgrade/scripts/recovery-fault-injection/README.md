# MP716 故障注入（实验室）

**禁止**对在线生产设备执行破坏性项。刷写需 `CONFIRM_LAB_FLASH=YES` / 明确授权。

架构与验收标准见 [mp716-anti-brick-recovery-architecture.md](../../docs/mp716-anti-brick-recovery-architecture.md)。

## 已有自动化（主机 / 模拟）

| 场景 | 脚本 / 测试 | 证据 |
|------|-------------|------|
| 升级掉电不等于成功 | `tests/fault-injection/test_apply.py` | fake MTD `unrecoverable` |
| 配置失败回滚 | `integration/ram-web/tests/apply-task-settings.uc` 等 | 快照保留 |
| WiFi beacon 恢复 | `tests/integration/test_wifi_boot_recover.py` | logread 模式 |
| 014 迁移凭据 | `test_stock_migration_credentials.py` | uci-defaults |
| RS 状态机（纯函数） | `integration/ram-web/tests/recovery-supervisor.uc` | JSON passed |

## 一键（实验室自研栈在线）

```powershell
$env:ROUTER_HOST = '192.168.199.1'   # 可选
# 有线不可达时先（管理员）: scripts\lab\fix-lab-lan-ethernet.ps1
scripts\lab\deploy-recovery-lab.ps1
scripts\lab\run-recovery-fault-injection-lab.ps1
```

产物目录：`build/recovery-lab-<时间戳>/report.json`。

## 待实机脚本（模板）

在 `192.168.199.1` 自研栈上，亦可由操作者逐条执行并归档日志。

| ID | 注入 | 操作示例 | 期望 |
|----|------|----------|------|
| F01 | uhttpd 退出 | `/etc/init.d/uhttpd stop` | RS 重启 uhttpd；`GET system/recovery/status` → `webHealthy` |
| F02 | 静态资源损坏 | `mv /www/index.html /tmp` | `webHealthy=false`；**不**自动删配置 |
| F03 | dropbear 停止 | `/etc/init.d/dropbear stop` | RS 有限重启；WAN SSH 仍关闭 |
| F04 | dnsmasq 停止 | `/etc/init.d/dnsmasq stop` | RS 重启；LAN DHCP 恢复 |
| F05 | 错误 LAN IP | config-task 提交不可达网段 | 超时 rollback（浏览器或 cancel） |
| F06 | 升级中 reboot API | 升级进行中 `POST system/reboot` | `DEVICE_BUSY` |
| F07 | Failsafe 按键 | 按住 RESET 至 timeout | `recovery_mode=1`；候选 192.168.1.1 |
| F08 | 升级中断 | 刷写中断电（**最后做**） | U-Boot/串口恢复；状态 `FAILED` |

采集：`scripts/firmware-migration/collect-device-state.ps1`、串口日志、`/var/log/mp716-recovery.log`。

## 通过标准（每条）

- Device ID / 流量账本 / limitspeed 策略未被误清（对照注入前 `collect-device-state`）。
- 未验证项在验收报告中标 **UNVERIFIED**，不得写 PASS。