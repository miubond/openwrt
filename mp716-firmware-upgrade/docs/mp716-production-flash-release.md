# MP716 正式生产 Web 固件升级放行规范

更新：2026-11-26

## 三档策略

| 策略 | 镜像默认 | `flashUpgradeEnabled` | 说明 |
|------|----------|------------------------|------|
| **development** | TEST / 开发 | 仅 `allow-flash-upgrade` | 默认禁止 Web 刷写 |
| **laboratory** | 实验室 | `allow-flash-upgrade` **或** gate+platform | 不改变生产逻辑 |
| **production** | **RELEASE** | 平台已验收，恢复已验证或有管理员豁免，设备公钥与批准的指纹一致 | 使用已验签任务提交刷写 |

配置：`/etc/mp716-upgrade/upgrade-policy`  
实现：`integration/ram-web/upgrade-policy.uc`

## RELEASE 镜像写入

构建 overlay 时执行：

```sh
bash scripts/write-release-upgrade-policy-overlay.sh "$STAGING_ROOT"
```

写入：

- `upgrade-policy` = `production`
- `flash-gate` = `closed`
- `platform` = `unconfirmed`

镜像默认等待设备验收。放行前须记录串口恢复演练、登记已确认的硬件修订、配置与正式包匹配的 RELEASE 公钥，并完成 [生产验收](production-acceptance.md)。

## 在线设备转生产（非 SSH touch）

记录真实串口恢复演练和平台验收结果。验收记录包含 `board=yunxm,mp716`、实际 `hardware_revision`、`serial_recovery=PASS`、`platform_validation=PASS` 和 `release_key_sha256`。签名公钥从正式发布流程登记。

```sh
sh /usr/share/mp716/mp716-open-production-gate.sh --acceptance-record /path/to/acceptance-record
```

脚本在板型、硬件修订、验收结果及公钥指纹全部匹配时写入放行状态，并移除实验室开关。公钥变更需要重新核对放行记录。

管理员明确同意免除本设备的恢复验收时，在该设备的 `/etc/mp716-upgrade/recovery-policy` 登记 `operator-waived`，并在放行记录中如实填写 `serial_recovery=NOT_VERIFIED`。验证板型、硬件修订、平台与发布公钥后，放行脚本以 `operator-approved` 登记刷写门。设备会继续报告恢复未验证。

## 用户可见流程（UpgradeNativePage）

1. 选择 `.mp716upd` → **校验固件**（`job_id` + VERIFIED）
2. 启用刷写时 → **开始升级** → 二次确认
3. `POST firmware-v2/apply` 再验签 → `mp716-sysupgrade` 异步刷写
4. 重启等待页 → `boot-verify` → `BOOT_CONFIRMED` → 写 `installed.at`

生产策略拒绝单次上传直接刷写。通过 `firmware-v2/apply` 提交已验签任务。

## 状态机（对外）

`UPLOADING` → `VERIFIED` → `SUBMITTED` → `APPLYING` → `REBOOTING` → `BOOT_CONFIRMED` | `FAILED` | `UNKNOWN`

- HTTP `flash_write=true` **不等于**成功；`upgraded=false` 直至重启核验。

## 实机验收（§九）——禁止自动执行

必须在**专用测试机**、人工授权后逐项记录于 `docs/production-acceptance.md`。  
**禁止**对本对话中的在线生产设备自动刷写。

## 相关代码

| 模块 | 路径 |
|------|------|
| 策略 | `upgrade-policy.uc` |
| 任务 | `firmware-job.uc` |
| HTTP | `httpd.uc` |
| 前端 | `UpgradeNativePage.vue` + `applyFirmwareV2` |
| 刷写 | `mp716-sysupgrade` |
| 确认 | `firmware-boot-confirm.uc` |
