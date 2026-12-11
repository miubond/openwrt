# U-Boot / TTL / TFTP 救砖 — 售后操作说明（草案）

> 全部步骤 **UNVERIFIED**，直至在实验室机留存串口日志并填入 `production-acceptance.md`。

## 前提

- 保留原厂 **U-Boot**（不刷写 u-boot 分区）
- 救砖仅重写 **firmware** 或经确认的 RAM 启动后再写 firmware
- 已知良好镜像：原厂 `014.bin` 或实验室备份 `MP716-firmware-backup-before-014-*.bin`（8060928 字节 dump 仅救砖用，非升级包）

## 建议步骤（待实机填空）

1. TTL 57600 8N1（以实机 DTS/丝印为准）接 UART0  
2. 上电中断 autoboot → U-Boot 提示符  
3. 记录 `printenv` / `mtdparts`（**未经审批不得 setenv**）  
4. RAM 启动：initramfs 路径见发布 `*-initramfs*` 产物 — **先不刷 Flash 测 RAM 启动**  
5. TFTP：将已审计 `014.bin` 或 factory_recovery 载荷写入 RAM 再 `mtd write` 到 firmware  
6. 启动后核对：原厂 React Web 或自研 `/cgi-bin/mp716`（视写入镜像）

## 与自研 API 恢复的关系

- 已运行自研且 SSH 可用：`scripts/firmware-migration/test-native-to-factory.ps1` 或 Skill `mp716-ssh-restore-stock-014`
- 已运行自研且仅 Web：factory_recovery 包 + 研发入口（**apply UNVERIFIED**）
- 无法启动：仅串口/TFTP 路径