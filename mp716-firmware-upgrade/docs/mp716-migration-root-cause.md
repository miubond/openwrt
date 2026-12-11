# MP716 原厂 014 ↔ 自研迁移 — 根因与分析台账

> **规则**：无 TTL 串口证据前，不得将推测标为最终根因。所有未闭环项为 **UNVERIFIED**。

## 硬件基线（已文档化，非全部实机复验）

| 项 | 值 |
|----|-----|
| SoC | MT7628AN |
| Flash | 8 MiB SPI NOR，单 `firmware` 分区，无 A/B |
| RAM | 64 MiB 标称 |
| U-Boot | 192 KiB @0 |
| Config | 64 KiB |
| Factory | 64 KiB（MAC/校准） |
| firmware | 0x050000，0x007B0000，擦除 64 KiB |

禁止未经验证修改分区表或 Bootloader。

## 镜像类型（不得混淆）

| 类型 | 用途 | 能否网页/CGI 升级 |
|------|------|-------------------|
| `HUAYI_ZC-AP_…_014.bin` | 原厂升级包 | 原厂 streamid=4 **UNVERIFIED 实机** |
| `factory-mtd-from-device.bin` | firmware 分区 dump | **禁止**当升级包 |
| 自研 `sysupgrade` / MP716BIN | 自研入口 | 原厂 CGI **拒绝** |
| `factory-install-014` 候选 | 首迁统一 BIN | 须 ZC-AP 名 + 离线门 |
| `factory-recovery` 签名包 | 自研→014 恢复 | 设备 apply **UNVERIFIED** |

## 已有静态审查（离线）

- 原厂 `cgi_stream.cgi` streamid=4：uImage magic、头 CRC、内核 CRC、型号名（见 `vendor-cgi-upgrade.md`）
- 自研 `mp716-upgraded` / `manifest` / `inspect_payload` 结构门
- `stage-factory-install.py`：ZC-AP 重命名 **不等于** 实机兼容完成

## 失败模式假设（待串口验证）

| 现象 | 假设 | 状态 |
|------|------|------|
| 变砖 | 写入超限 / 掉电 / 镜像非 ZC-AP | UNVERIFIED |
| 启动失败 | uImage load/解压 RAM 不足 | UNVERIFIED |
| 网络不可达 | 首启未跑 bootstrap / 错误 UCI 继承 | UNVERIFIED |
| 配置异常 | 首装错误保留原厂完整 overlay | 政策：首装 **不** 全量继承 |

## 成功 vs 失败设备对比（待填）

| 字段 | 成功机 | 失败机 |
|------|--------|--------|
| TTL 启动日志 | | |
| 写入后 mtd3 哈希 | | |
| 镜像 uImage Name | | |
| RAM free 校验时 | | |

## 关联工具

- `scripts/firmware-migration/verify-firmware.py`
- `factory-migration-image-report.json`
- `scripts/firmware-migration/compare-partition-hashes.py`