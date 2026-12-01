# MP716 原厂 014 网页升级离线核验

样本来自 8 MiB 的 `mp716-fullflash.bin`。原厂根文件系统内的 `/etc/openwrt_version` 为 `014`。以下结果来自 Flash 原始字节、SquashFS 内的升级脚本、MIPS 静态反汇编和 GitHub 构建产物。未连接路由器、运行原厂升级程序或写入 Flash。

## 原厂网页怎样验证和启动升级

原厂 `cgi_stream.cgi` 的 SHA-256 为 `8102f1721c5c2993dcaf5f39db5e6bfa19b8f647d84ed7c3d9899ce8201e0322`。`streamid=4` 把固件暂存到 `/tmp/firmware.img`，再从文件起点读取 64 字节 uImage 头并执行这些检查：

- uImage `Name` 与设备的 `about_system.product_model` 一致。样本的出厂品牌配置 `/etc/huayi/brand_info/enterprise_info` 记录为 `ZC-AP`，外壳和管理页面的型号为 `MP716`。
- uImage magic 必须为 `0x27051956`。
- 头部 CRC32 使用整个 64 字节头，计算前将头部 CRC 字段置零。
- 数据 CRC32 的范围是 uImage 头声明的内核数据，截止于内核末端。

镜像校验失败路径返回 `4008` 并删除暂存文件。上传解析也可能返回同一错误码。通过镜像检查后，CGI 调用 `huayi-reset upgrade`。`huayi_core` 再把同一路径交给原厂 `sysupgrade`。原厂 `/lib/upgrade/platform.sh` 指定目标为 `firmware`。原厂 `sysupgrade -T` 运行平台检查，覆盖范围比网页 CGI 小。

在上述镜像校验函数中未看到独立的 SquashFS 完整性校验或 RSA、Ed25519 验签。已确认的两项 CRC32 用于检查数据完整性。厂商升级包的完整规格和目标硬件运行时行为仍待核验。网页走到成功分支就会触发升级，因此实机网页上传应作为刷写验收处理。

## 样本和自研构建对比

绝对偏移以整片 Flash 起点为基准，`firmware` 从 `0x050000` 起，容量为 8,060,928 字节。

| 镜像 | 文件大小 | uImage Name | 头 CRC / 内核 CRC | SquashFS 起点 | SquashFS 结束（不含） |
| --- | ---: | --- | --- | --- | --- |
| 原厂 014 重建候选 | 6,799,364 | `ZC-AP` | 通过 / 通过 | `0x17DB89` | `0x6CAA11` |
| 自研 1.0.15 原生 sysupgrade | 6,947,079 | `MIPS OpenWrt Linux-6.12.112` | 通过 / 通过 | `0x235CE9` | `0x6E55E1` |
| 自研 1.0.18 原生 sysupgrade | 6,947,079 | `MIPS OpenWrt Linux-6.12.112` | 通过 / 通过 | `0x235D11` | `0x6E5B41` |

重建文件 `MP716-014-reconstructed-web-candidate-UNVERIFIED.bin` 的 SHA-256 为 `453f229df4654e952908409f442ce3466da359075794b49f849c02793df58d21`。它逐字节等于备份中的 `[0x050000, 0x6CC004)`，含 `0x6CB000` 和 `0x6CC000` 两处 `DE AD C0 DE`。后续 JFFS2 从 `0x6D0000` 起，位于候选文件之外。目前只确认了这些标记在备份中的位置，网页校验函数中未观察到对它们的检查。

两份自研原生镜像的 OpenWrt `supported_devices` 都是 `yunxm,mp716`，加载地址和入口地址都是 `0x80000000`，且均可容纳于 `firmware` 分区。它们的 uImage 名称与样本原厂网页预期的 `ZC-AP` 不符。自研 `.mp716upd` 从 `MP716UPD` 标识开始，供自研后台验签使用。

## 1.0.15 构建来源和发布状态

1.0.15 来自 GitHub Actions `45949894426`，构建提交 `145d5d23aef9add0356d579f66d33f577abd132d`。`versioned-release.zip` 与 Actions 公布的 SHA-256 一致，并通过内部 41 个 `sha256sums` 条目校验。归档含原生 sysupgrade、initramfs、`release-manifest.json`、校验清单以及测试签名的 `test.mp716upd`。原生 sysupgrade 的 SHA-256 为 `8715dbe4c0fa77d5942be6ac652adbd6181e8e6eddc8930a057666dc5baaad03`。

## 首次安装候选产物

MP716 Firmware Package 的完整构建从已核验的原生 sysupgrade 生成 `MP716-{version}-factory-install-014-UNVERIFIED.bin`。候选镜像将 uImage 名称设为 `ZC-AP`，重算 uImage 头部与 OpenWrt fwtool 尾部的 CRC。内核、SquashFS、原生填充和板型元数据沿用同一构建。候选文件、SHA-256 清单和离线报告由 CI 作为独立的内部测试产物上传。正式签名的 `.mp716upd` 仍从原生 sysupgrade 打包。

首次迁移和原厂恢复仍为 `UNVERIFIED`。首迁验收需覆盖原厂网页接受及写入、U-Boot 启动、已核对 PCB 修订的 LAN/WAN、Web/SSH、MAC 与无线校准、原厂配置迁移，以及之后的 `.mp716upd` 在线升级。恢复镜像需单独验证恢复入口和写入范围。
