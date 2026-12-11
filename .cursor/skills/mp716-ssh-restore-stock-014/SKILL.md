---
name: mp716-ssh-restore-stock-014
description: >-
  Restores the laboratory MP716 to vendor stock firmware 014 over SSH by writing
  only the firmware MTD partition (not bootloader/config/factory). Covers image
  audit, backup, PuTTY upload, mtd write, and post-reboot checks. Use when the
  user asks to restore stock 014,刷回原厂014, SSH recovery to HUAYI, or revert
  from self-built OpenWrt to vendor BIN.
---

# MP716：SSH 恢复原厂 014

## 适用与禁止

| 可以做 | 不要做 |
|--------|--------|
| 只写 MTD 标签 **`firmware`**（实机常为 `mtd3`，8,060,928 字节） | 写 u-boot / config / factory |
| 使用原厂**升级包** `.bin`（`ZC-AP` uImage） | 用 `factory-mtd-from-device.bin`（分区 dump，含 JFFS2，不可当升级包） |
| 自研 OpenWrt 运行中通过 SSH + `mtd write` | 自研 Web 上传 `.mp716upd` 刷原厂包（不接受） |

实验室默认管理地址：**192.168.199.1**（有线 LAN）。刷回原厂后地址可能仍保留迁移配置，也可能回到出厂 LAN，以实机为准。

## 原厂升级包（权威校验）

- 文件名：`HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin`
- 大小：6,815,748 字节
- SHA-256：`28b9a075a5e298159a0a49b5372659d264a8cf686c8171ef2d7dff8320e02733`

刷写前必须在 PC 上跑审计（**不写 Flash**）：

```text
python mp716-firmware-upgrade/packer/audit_vendor_image.py "路径/到/014.bin"
```

要求 `status` 为 `HASH_MATCHED`。细节见 [reference.md](reference.md) 与仓库 `docs/mp716-ssh-restore-stock-014.md`。

## 前置条件

1. PC **有线**接路由器 LAN；`ping 192.168.199.1` 通。
2. 自研栈上 SSH：`root` + 用户提供的密码（**不要**写进仓库；用 `$env:ROUTER_SSH_PASSWORD` 或会话中询问）。
3. Windows：**PuTTY** `plink` / `pscp`（默认 `C:\Program Files\PuTTY\`）。
4. 主机密钥变化时：`ssh-keygen -R 192.168.199.1`，或 plink `-hostkey SHA256:...`（刷机后指纹会变）。

网线未插时先排障：`.cursor/skills` 同仓库可配合 `mp716-firmware-upgrade/scripts/lab/fix-lab-lan-ethernet.ps1`。

## 工作流（Agent 按序执行）

```
进度：
- [ ] 1. 审计 014.bin 哈希与结构
- [ ] 2. SSH 连通，确认 /proc/mtd（firmware=0x7b0000）
- [ ] 3. 路由器上 dd 备份 mtd3 → 拉取到 PC Downloads
- [ ] 4. pscp 上传 014.bin → /tmp/stock014.bin，设备上 sha256sum 核对
- [ ] 5. mtd -r write /tmp/stock014.bin firmware（会重启，连接会断）
- [ ] 6. 重启后验收：HTTP 原厂 React；/cgi-bin/mp716/ 404；SSH 可能关闭
```

### 3–5 命令模板（PowerShell）

将 `$pwd`、`$hk`、`$stock` 换成实机值；**先**设 `$env:ROUTER_SSH_PASSWORD`。

```powershell
$RouterHost = '192.168.199.1'
$pwd = $env:ROUTER_SSH_PASSWORD
$hk = 'SHA256:<当前指纹>'   # 或省略，让 OpenSSH/用户已更新 known_hosts
$plink = 'C:\Program Files\PuTTY\plink.exe'
$pscp  = 'C:\Program Files\PuTTY\pscp.exe'
$stock = 'C:\Users\dev\Downloads\HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin'
$backup = "$env:USERPROFILE\Downloads\MP716-firmware-backup-before-014-$(Get-Date -Format 'yyyyMMdd-HHmmss').bin"

& $plink -ssh "root@$RouterHost" -pw $pwd -hostkey $hk -batch `
  'dd if=/dev/mtd3 of=/tmp/mtd3-backup-pre014.bin bs=65536 2>/dev/null; ls -l /tmp/mtd3-backup-pre014.bin'
& $pscp -pw $pwd -hostkey $hk "root@${RouterHost}:/tmp/mtd3-backup-pre014.bin" $backup
& $pscp -pw $pwd -hostkey $hk $stock "root@${RouterHost}:/tmp/stock014.bin"
& $plink -ssh "root@$RouterHost" -pw $pwd -hostkey $hk -batch 'sha256sum /tmp/stock014.bin'
& $plink -ssh "root@$RouterHost" -pw $pwd -hostkey $hk -batch 'sync; mtd -r write /tmp/stock014.bin firmware'
```

`mtd -r` 成功会重启；plink 超时/断线**不一定**表示失败，需用 HTTP/ ping 验收。

### 验收（刷后）

| 检查 | 原厂 014 预期 |
|------|----------------|
| `http://192.168.199.1/` | 原厂 React（`react-cms`、`/static/js/`），非 Vue `/mp716/` |
| `/cgi-bin/mp716/auth/prelogin` | 404 |
| `/cgi-bin/cgi_huayi.cgi` | 存在（未登录可能 500） |
| TCP 23 / 22 | **23** 开放；刷后 **22** 常关闭。口令见下表；临时 SSH 见 [文档 § Telnet 流程](../../../mp716-firmware-upgrade/docs/mp716-ssh-restore-stock-014.md)；脚本 `scripts/lab/telnet-run.py`、`scripts/lab/stock-014-temp-lan-ssh.sh` |

刷回 014 后若需维护但无 SSH：先 **Telnet** `root@192.168.199.1:23`，再按需跑临时 Dropbear（勿与「自研 SSH 刷 014」前置混淆——刷写前仍需自研栈的 **22**）。

### 回滚

用步骤 3 保存的 `MP716-firmware-backup-before-014-*.bin`（8,060,928 字节）在**仍运行自研系统且 SSH 可用**时，同样 `mtd -r write <备份> firmware`。原厂运行中回滚自研需另走签名升级包，不在本 Skill 范围。

## 一键脚本（可选）

用户已确认刷写时：

```powershell
$env:ROUTER_SSH_PASSWORD = '<root密码>'
$env:ROUTER_SSH_HOSTKEY = 'SHA256:...'   # 可选
powershell -ExecutionPolicy Bypass -File .cursor/skills/mp716-ssh-restore-stock-014/scripts/restore-stock-014.ps1 `
  -StockPath 'C:\Users\dev\Downloads\HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin'
```

加 `-WhatIf` 只审计+备份，不写 Flash。

## 相关仓库文档

- [mp716-bidirectional-migration-program.md](../../../mp716-firmware-upgrade/docs/mp716-bidirectional-migration-program.md) — 双向闭环总览
- [scripts/firmware-migration/README.md](../../../mp716-firmware-upgrade/scripts/firmware-migration/README.md) — 离线/实验室脚本
- [mp716-ssh-restore-stock-014.md](../../../mp716-firmware-upgrade/docs/mp716-ssh-restore-stock-014.md) — 完整记录与 2026-12-11 实机验收
- [firmware-format.md](../../../mp716-firmware-upgrade/docs/firmware-format.md) — 014 包 vs 分区 dump
- [flash-layout.md](../../../mp716-firmware-upgrade/docs/flash-layout.md) — 分区偏移
- [mp716-oem-stock-login-upgrade.md](../../../mp716-firmware-upgrade/docs/mp716-oem-stock-login-upgrade.md) — 原厂登录与 SSH 约定

## 风险（向用户说明）

- 写的是**当前运行系统**所在分区；刷写中掉电可能变砖，依赖串口/U-Boot。
- 不承诺保留 Wi‑Fi/管理员密码；保留配置取决于刷前 flash 状态，与「升级包」路径无关。
- 未经用户明确确认不得执行 `mtd write`。