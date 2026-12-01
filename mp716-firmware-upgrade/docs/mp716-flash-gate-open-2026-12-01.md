# 生产刷写门开启记录（2026-12-01）

设备：`192.168.199.1`（`yunxm,mp716`，`hardware_revision=mp716-mt7628an-64m-8m`）  
运行固件：`1.0.19`；Web：`0.2.4`

## 放行结果

| 项 | 值 |
|----|-----|
| `upgrade-policy` | `production` |
| `platform` | `confirmed` |
| `flash-gate` | `operator-approved` |
| `recovery-policy` | `operator-waived`（串口救砖未单独复验，管理员豁免） |
| `production-release.sha256` | 与 `upgrade.pub` 一致 |
| API | `flashUpgradeEnabled=true`，`validationOnly=false` |

执行：`mp716-open-production-gate.sh --acceptance-record`（`serial_recovery=NOT_VERIFIED` + 已登记豁免）。

## 后续默认

`scripts/deploy-admin.ps1` 默认保持刷写门开启；需要仅验签时使用 `-ClosedFlash`。
