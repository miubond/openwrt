# MP716 SSH 恢复原厂 014 — 参考

## MTD 布局（yunxm,mp716）

| 标签 | 典型 dev | 大小 | 只读 |
|------|----------|------|------|
| u-boot | mtd0 | 0x30000 | 是 (flags 0x800) |
| config | mtd1 | 0x10000 | 是 |
| factory | mtd2 | 0x10000 | 是 |
| firmware | mtd3 | 0x7b0000 (8060928) | 可写 |

`kernel` / `rootfs` / `rootfs_data` 为运行中子分区视图，刷写整包应对 **`firmware`** 标签，不要手选 mtd 编号除非已与 `cat /proc/mtd` 核对。

## 镜像类型对照

| 文件 | 大小 | 用途 |
|------|------|------|
| `HUAYI_ZC-AP_..._014_2024-11-13.bin` | 6815748 | 原厂网页/stream 升级包；SSH 恢复应用此文件 |
| `factory-mtd-from-device.bin` | 8060928 | 某时刻 firmware 分区只读副本；**禁止**当 014 升级包写回 |

参考哈希见 `mp716-firmware-upgrade/docs/audit/vendor-image-audit.json` 与 `device-firmware-partition.json`。

## OpenSSH 主机密钥冲突

自研栈多次刷机后 Dropbear 主机钥会变。症状：`REMOTE HOST IDENTIFICATION HAS CHANGED`。

```powershell
ssh-keygen -R 192.168.199.1
ssh -o StrictHostKeyChecking=accept-new root@192.168.199.1
```

PuTTY 需 `-hostkey SHA256:<指纹>` 或更新缓存。

## 2026-12-11 实验室验收摘要

| 项 | 值 |
|----|-----|
| 设备 | 192.168.199.1，有线 100 Mbps |
| 写前备份 | `MP716-firmware-backup-before-014-20261211-092545.bin`，SHA-256 `eea72c90f01e009ac934dcdaa2b2d000d2f5bf60390ae5a91cb6d2a6a9b6b5db` |
| 写入命令 | `mtd -r write /tmp/stock014.bin firmware` |
| 刷后 HTTP | 原厂 React；`/cgi-bin/mp716/` 404 |
| 刷后 SSH :22 | 上午约 12 次探测均未监听；下午 Telnet `root`/`admin` OK，临时 LAN SSH 监督逻辑已验收 |

## 014 上 Telnet / 临时 LAN SSH

完整步骤（探测 → Telnet `root` → 可选临时 Dropbear → cleanup）见 [mp716-ssh-restore-stock-014.md § 原厂 014：LAN Telnet 与临时 SSH](../../../mp716-firmware-upgrade/docs/mp716-ssh-restore-stock-014.md)。

| 工具 | 路径 |
|------|------|
| PC 非交互 Telnet | `mp716-firmware-upgrade/scripts/lab/telnet-run.py` |
| 路由器临时 SSH 生成器 | `mp716-firmware-upgrade/scripts/lab/stock-014-temp-lan-ssh.sh` |

要点：

1. **23** 开放；刷回后 **22** 常关闭，且多数 014 **无** 闪存内 `dropbear`。
2. Telnet：**root** + 设备当前 shadow（实验室导入改密备份后可为 **`admin`**，2026-12-11 已验收）。
3. 临时 SSH：mipsel **`dropbearmulti`** 进 `/tmp`，`-l br-lan -p <LAN_IP>:22`，15 分钟看门狗 + `cleanup.sh`。

自研 root 密码 `12345678` 仅适用于刷**前**的 OpenWrt 会话，不适用于刷后的原厂网页/SSH。