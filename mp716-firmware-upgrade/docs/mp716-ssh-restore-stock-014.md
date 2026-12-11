# MP716：SSH 恢复原厂 014

适用于实验室设备（默认 `192.168.199.1`）在**自研 OpenWrt 已启动、SSH 可登录**时，写回华翼原厂 **014** 升级包。不经过自研 Web 升级（`.mp716upd`），也不接受分区 dump 冒充升级包。

**Agent Skill（下次优先读）：** 仓库 `.cursor/skills/mp716-ssh-restore-stock-014/SKILL.md`

双向闭环总览见 [mp716-bidirectional-migration-program.md](mp716-bidirectional-migration-program.md)。

## 镜像

| 项 | 值 |
|----|-----|
| 文件 | `HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin` |
| 大小 | 6,815,748 |
| SHA-256 | `28b9a075a5e298159a0a49b5372659d264a8cf686c8171ef2d7dff8320e02733` |
| 审计 | `python packer/audit_vendor_image.py <路径>` → `HASH_MATCHED` |

勿使用 `factory-mtd-from-device.bin`（8060928 字节分区副本）。见 [firmware-format.md](firmware-format.md)。

## Flash 范围

仅 **firmware** 分区（DTS `0x50000` / 长度 `0x7b0000`）。u-boot、config、factory 保持只读。命令使用 MTD **标签** `firmware`，不用猜 mtd 编号（实机常为 `mtd3`）。

```sh
sync
mtd -r write /tmp/stock014.bin firmware
```

`-r` 成功后自动重启。

## Windows 操作摘要

1. 有线 LAN，`ping` 通管理地址。
2. 环境变量：`ROUTER_SSH_PASSWORD`（及可选 `ROUTER_SSH_HOSTKEY`）。
3. PuTTY `plink` / `pscp` 上传 `014.bin` 到 `/tmp/stock014.bin`，`sha256sum` 与上表一致。
4. 写前 `dd if=/dev/mtd3` 备份并拉到 PC（文件名建议 `MP716-firmware-backup-before-014-<时间>.bin`）。
5. 执行 `mtd -r write`；断线后用 HTTP 验收。

可执行脚本（需用户确认密码）：

```powershell
powershell -ExecutionPolicy Bypass -File ..\.cursor\skills\mp716-ssh-restore-stock-014\scripts\restore-stock-014.ps1 `
  -StockPath 'C:\Users\dev\Downloads\HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin'
```

`-WhatIf`：只审计 + 备份，不写 Flash。

## 刷后预期

- 管理页为原厂 **React**（`/static/js/…`），`/cgi-bin/mp716/` **404**。
- **SSH 22 可能未监听**；用网页 **admin** + 出厂网页密码。SSH 需在原厂后台开启；root 口令与网页 admin 可能不同（见 [mp716-oem-stock-login-upgrade.md](mp716-oem-stock-login-upgrade.md)）。
- 管理 IP 可能仍为迁移后的 `192.168.199.1/24`，视刷前配置而定。

## 2026-12-11 实机记录

| 步骤 | 结果 |
|------|------|
| 014.bin 审计 | `HASH_MATCHED` |
| 写前备份 | `C:\Users\dev\Downloads\MP716-firmware-backup-before-014-20261211-092545.bin`，SHA-256 `eea72c90f01e009ac934dcdaa2b2d000d2f5bf60390ae5a91cb6d2a6a9b6b5db` |
| `mtd -r write /tmp/stock014.bin firmware` | 设备重启；HTTP 已切回原厂界面 |
| 刷后 SSH :22 | 连续探测未开放 |

回滚自研：在 SSH 仍可用的自研系统上，对写前 8060928 备份执行同类 `mtd write`；或刷签名 `.mp716upd`（见 [release-hardware-closed-loop.md](release-hardware-closed-loop.md)）。

## 风险

刷写运行中系统、中途掉电可能变砖；串口救砖见 [recovery-plan.md](recovery-plan.md)、[release-hardware-closed-loop.md](release-hardware-closed-loop.md)。未经明确授权不得对生产机执行。