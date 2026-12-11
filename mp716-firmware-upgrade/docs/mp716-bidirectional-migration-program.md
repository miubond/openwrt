# MP716 双向迁移闭环项目定义

目标闭环：

**原厂 014 → 自研 OpenWrt 25.12.6 最新 → 原厂 014 → 再次自研最新**

## P0 交付物

| 交付物 | 路径/工具 | 状态 |
|--------|-----------|------|
| 迁移验证工具 | `scripts/firmware-migration/` | 已落地（离线） |
| 镜像报告 | `factory-migration-image-report.json` | `verify-firmware.py` |
| factory_recovery 签名 | `packer/sign_factory_recovery.py` | 已落地 |
| SSH 恢复 014 Skill | `.cursor/skills/mp716-ssh-restore-stock-014/` | 2026-12-11 单次实机 |
| 研发恢复入口 API | `factory-recovery.uc` | 可见性+审计；apply UNVERIFIED |
| 升级互斥（自研） | `firmware-job` + `system-admin` 重启屏蔽 | 已加强 |
| 原厂入口保护 | 不可改 CGI 时残余风险 | **UNVERIFIED** |
| 10 轮双向刷写 | `test-*.ps1` | **UNVERIFIED** |
| TTL/TFTP 救砖 | `mp716-uboot-recovery.md` | **UNVERIFIED** |

## 策略摘要

- **只写 firmware**；保留 U-Boot / Config / Factory。
- **首装**不直接继承原厂完整 overlay；白名单迁移见 `stock-014-network-migration.md`。
- **恢复原厂**默认不保留自研配置；云端档案/VPN/账本由 `cloud-factory-reset.sh` 与策略控制（须单独验收）。
- **禁止**关闭签名校验、全局强制刷写、用分区 dump 冒充升级包。
- **容量**：生产 span ≤ 6.6875 MiB 硬顶，目标 ≤ 6.5 MiB（见 `mp716-firmware-size-budget.md`）。

## 执行门禁

1. 离线 `verify-firmware.py` 全部 error 级 PASS  
2. `compare-partition-hashes` 保护分区未变  
3. 实验室 `CONFIRM_LAB_FLASH=YES`  
4. 禁止对在线生产设备自动刷写  

## 验收矩阵

详见 `migration-acceptance-report.py` 生成稿与 `mp716-bidirectional-upgrade-report.md`。