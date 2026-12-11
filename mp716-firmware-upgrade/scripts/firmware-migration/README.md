# MP716 双向迁移工具链

**禁止**默认刷写。实机写入仅实验室设备 + `CONFIRM_LAB_FLASH=YES` / `CONFIRM_RELEASE_FLASH=YES`。

## 阶段顺序

1. 源码与备份审查（`docs/mp716-migration-root-cause.md`）
2. 离线镜像门（`verify-firmware.py` → `factory-migration-image-report.json`）
3. TTL / TFTP / RAM 启动（`docs/mp716-uboot-recovery.md`，**UNVERIFIED** 直至有日志）
4. 实验室双向 Flash（`test-*.ps1 -AuthorizeFlash`）
5. 验收报告（`migration-acceptance-report.py`）

## 脚本

| 脚本 | 作用 |
|------|------|
| `verify-firmware.py` | 十类结构/容量/CGI 名检查；区分 stock bin / partition dump / mp716upd |
| `compare-partition-hashes.py` | 整片 Flash 分区 SHA-256 |
| `collect-device-state.ps1` | SSH 只读采集 |
| `test-factory-to-native.ps1` | 014 → 自研包离线门 + 可选 E2E 刷写 |
| `test-native-to-factory.ps1` | 自研 → 014 / factory_recovery 离线门 + 可选 SSH mtd |
| `migration-acceptance-report.py` | 合并 JSON 为验收 Markdown |

## 原厂备份资产（不进 Git）

期望文件名：`mp716-fullflash.bin`、`mp716-bootloader.bin`、`mp716-config.bin`、`mp716-factory.bin`、  
`HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin`、提取的 014 候选镜像。

**不得**将 `factory-mtd-from-device.bin`（分区 dump）当作正式网页升级包。

## factory_recovery 包

```text
python packer/sign_factory_recovery.py --stock-bin <014.bin> --private-key <seed> \
  --hardware-revision mp716-mt7628an-64m-8m --out build/MP716-stock014.factory-recovery.mp716upd
```

签名工具核对 014 原始文件的 SHA-256，在同一擦除范围内追加 MP716 的 OpenWrt 校验元数据，并对整个负载签名。旧的测试恢复包需要重新打包才能通过镜像预检。

提交回退需要设备端的原厂恢复开关、专用入口和二次确认。回退使用不保留配置的标准 sysupgrade 验证和刷写流程。测试签名、离线板型预检及模拟刷写已验证，真机写入及重启后验收仍为 **UNVERIFIED**。
