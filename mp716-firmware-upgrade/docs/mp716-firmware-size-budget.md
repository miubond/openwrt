# MP716 固件容量预算（8 MiB Flash）

### 1.0.20 第一轮完整镜像体积对照（2026-12-02）

本地 Linux 对同一份含 USB/QMI 的 MP716 源码基线 `98e90ca0` 进行了 MIPS 编译。两次构建使用相同的内核、软件包功能与构建时间戳。

| 指标 | 优化前 | 优化后 |
|---|---:|---:|
| sysupgrade 文件（字节） | 7,471,367 | 7,340,295 |
| SquashFS（字节） | 5,410,904 | 5,322,388 |
| 内核头、内核和 SquashFS 跨度（字节） | 7,418,634 | 7,330,118 |
| 按 SquashFS 末尾对齐估算的 Overlay 空间 | 576 KiB | 704 KiB |

优化只在构建机执行。前端裁去未使用的国际化 API，原生程序使用包级链接优化，`tc-tiny` 使用紧凑的插件表。SquashFS 生成器同时比较原始布局与按内容分组、逐块选用 XZ 参数的布局，交付较小结果。两种布局使用原有 XZ 字典和校验方式。

**容量验收未通过。** 实测跨度超过 7,012,352 字节硬顶 317,766 字节。按本版本的 64 KiB 填充和签名尾部布局，为完整文件留足 1 MiB Overlay，签名前的跨度需降至 6,946,816 字节以内，仍需减少 383,302 字节。表中的 Overlay 来自镜像布局，真机挂载后的可写空间需另外实测。

### 1.0.20 第二轮体积对照

各项改动均以同一份 1.0.20 完整镜像为基线。

| 完整镜像实测 | 上轮结果 | 本轮结果 |
|---|---:|---:|
| sysupgrade 文件（字节） | 7,340,295 | 7,274,759 |
| SquashFS（字节） | 5,322,388 | 5,263,068 |
| 从内核头到 SquashFS 末尾（字节） | 7,330,118 | 7,270,798 |
| 按 SquashFS 末尾对齐后的剩余空间 | 704 KiB | 768 KiB |
| 按整个上传文件对齐后的剩余空间 | 640 KiB | 704 KiB |

完整镜像少占一个 64 KiB 擦除块。按可能写入整个上传文件计算，达到 1 MiB 预留仍需将内核和 SquashFS 的合计跨度再缩小 **323,982 字节**。本轮只进行了离线构建和验证，容量门禁拒绝发布。

- 无线驱动关闭 `MAC80211_DEBUGFS`。单独重编这一项使 SquashFS 减少 32,152 字节。全局 debugfs、Mesh、nl80211、两版射频微码均保留，四个无线模块的 vermagic、依赖和设备别名逐项一致。
- 构建机对同一份根文件系统增加第三种排列，按 ELF32 标志、文件类别、目录和文件大小排序。旧基线上单独减少 13,232 字节，原版解压器比对了 1,961 条目录记录和实际文件内容。构建始终从三份完整 SquashFS 中选择最小的结果。
- Jansson 使用上游公开符号规则，保留 `libjansson.so.4` 及其 81 个版本化公开接口。筛查镜像中的 322 个 ELF，均未引用隐藏的内部符号。新旧库在 MIPS 模拟器上各通过 18 个上游 API 测试。
- 在上述完整根文件系统上对照了 LZMA2 规范允许的 75 组上下文。构建脚本只增加在实测数据块上胜出的 13 组。使用固定版本 Linux 6.12.112 的 MIPS 解码代码核对了基线与优化布局各 34 个 XZ 流的 CRC32 和解压后 SHA256。两者每个解码实例都申请 1,078,232 字节，逐块解码没有新增内存申请。此测量只覆盖解码器本身。

**进一步筛查。** 首页能递归到达全部 63 个 Web 资源，收紧 Tailwind 源码扫描范围仅使 Web 单独压缩减少 16 字节。181 个内核模块已经剥离调试段。对当前内核试过的 13 组 LZMA 设置均未缩小压缩流；对已有 LTO 对象用 `-Oz` 重链 libnftables，结果逐字节一致。上述实验均未计入镜像节省量。

实机分区数据采于 2026-11-26，设备运行 OpenWrt 25.12.6，管理地址为 `10.251.0.140`。

### 1.0.20 功能取舍与整包体积

这轮使用含云上报热插拔脚本的完整文件树。原始 SquashFS 为 5,266,772 字节，SHA256 为 `c62b0499bc26ef91af480847fa3885993c72073295b29c88ebfcf9659d430ae8`。对照组固定内核、文件顺序、压缩器和时间戳，按 APK 所有权移除各功能独占的文件，保留共用库、管理页面及安装数据库。在这个基线上，内核与根文件系统还需减少 327,686 字节，才能在当前封装方式下预留 1 MiB。产品实际裁剪时还需重建软件包清单、同步后台的功能开关并验证对应硬件。

已接入一项保留全部功能的构建优化。SquashFS 的 XZ 编码器在每块的最优上下文上多试一个匹配长度。完整根文件系统从 5,266,772 变为 5,261,740 字节。原始镜像恰好跨过 64 KiB 边界 6 字节，用原来的内核、`padjffs2` 和 `fwtool` 重打内部 sysupgrade 后，文件从 7,340,295 变为 7,274,759 字节。原版解压器核对了全部 1,965 个路径，文件内容、权限、属主、时间戳、符号链接和设备号均一致。按完整文件计算，预留为 704 KiB，距 1 MiB 目标仍有差距。

下表以同一份完整功能镜像为对照。第二列为实际压缩的根文件系统差额，第三列按整个内部 sysupgrade 文件向上对齐 64 KiB 后计算。设备挂载 Overlay 后还要扣除文件系统开销。各行是独立方案，组合收益需重新测量。

| 单项或组合 | 根文件系统减少 | 预计 Flash 预留 | 功能影响 |
|---|---:|---:|---|
| 去掉 ASIX 与 Realtek 外接 USB 网卡及其专属依赖 | 48,447 B | 704 KiB | 对应 USB 网卡无法接入，内置 LAN/WAN、Wi-Fi 和通用 USB 网络继续保留 |
| 去掉 SQM/CAKE 智能队列 | 33,668 B | 704 KiB | 影响 QoS 页面与云端下发的带宽整形 |
| 同时去掉上述外接网卡和 SQM | 79,222 B | 768 KiB | 同时承担前两项的功能变化 |
| 去掉蜂窝 QMI 和 AT 组件 | 62,788 B | 704 KiB | 影响相关 4G 模组和自动读取 IMEI。缺少已配置的有效 IMEI 时，云上报及后续配置下发也受影响 |
| 去掉 PPTP | 45,552 B | 704 KiB | 失去 PPTP 客户端和服务端，保留 L2TP/IPsec |
| 保留 OpenVPN 客户端，去掉 DCO、LZ4、服务端端口共享 | 90,436 B | 768 KiB | 用户态 TUN 与 TLS 保留，需核对对端 LZ4 要求和关闭内核加速后的吞吐 |
| 去掉 OpenVPN 及仅由它使用的 DCO、LZ4 和 libnl 组件 | 253,945 B | 896 KiB | 失去 OpenVPN 客户端，保留 PPTP、L2TP/IPsec、WireGuard、共用 mbedTLS 与 UPnP |
| 去掉上述 OpenVPN 组件和 ASIX/Realtek 外接网卡 | 300,218 B | 960 KiB | 仍支持 PPTP、L2TP/IPsec 和 WireGuard，距内核加根文件系统的目标差 27,468 字节 |
| 去掉上述 OpenVPN 组件、ASIX/Realtek 外接网卡及 PPTP | 335,758 B | 1,024 KiB | 保留 L2TP/IPsec、WireGuard、4G 和 QoS。完整镜像少 384 KiB，但内核和根文件系统再增 8,073 字节就会越过目标边界 |
| 去掉 strongSwan 与 IPsec 专属模块 | 519,618 B | 1,152 KiB | 失去 L2TP/IPsec 预共享密钥加密，保留 OpenVPN、WireGuard 以及普通 L2TP |
| 去掉 PPTP、L2TP、IPsec，保留 OpenVPN 和 WireGuard | 602,750 B | 1,280 KiB | 移除前两种协议的客户端、服务端及其加密支持，保留有线 PPPoE、4G 和 QoS |

以上所有选项都用同一份内核及 OpenWrt 的 `padjffs2`、`fwtool` 完成了内部 sysupgrade 封装，并重新读取元数据核对。去掉 IPsec 的整包减少 512 KiB，去掉 PPTP/L2TP/IPsec 的整包减少 640 KiB。各裁剪方案均为测量样本；实施后还需签名并测试原厂 014 和自研后台两条升级路径。

OpenVPN 精简客户端已在 MIPS 模拟环境完成双向证书认证，协商 TLS 1.3 与 AES-256-GCM。证书名错误被拒绝，加密算法、摘要和 TLS 套件清单与原版相同。此验证未覆盖实机 TUN 转发、吞吐和现网对端。

全功能固件亦重编了内核及 nftables。MIPS 内核改用 `-Oz` 后压缩负载逐字节相同，nftables 的两份 ELF 单独 XZ 压缩合计多 136 字节。网页首页可达全部 63 个静态资源；上一轮收紧样式扫描的 Web 单独压缩收益为 16 字节。

## 实机分区（证据）

| 项 | 值 | 证据 |
|----|-----|------|
| Flash 芯片 | 8 388 608 B | `/proc/mtd` 各分区之和 |
| **firmware (mtd3)** | **8 060 928 B**（0x7B0000） | mtd3 |
| 擦除块 | 65 536 B | `erasesize` |
| rootfs_data (mtd6) | 1 114 112 B | mtd6；与 rootfs_data 预算对齐 |
| Overlay 可用 | **772 KiB** | `df /overlay` 2026-11-26 |
| u-boot / config / factory | 未扩大 | mtd0–2 固定 |

原始 JSON：`reports/device-size-probe-2026-11-26.json`

## 生产预算常量（代码）

见 `packer/size_budget.py`：

| 常量 | 字节 | 含义 |
|------|------|------|
| `PRODUCTION_TARGET_BYTES` | 6 815 744 (6.5 MiB) | 历史 JFFS2 起点，**目标**占用上界 |
| `PRODUCTION_MAX_BYTES` | 7 012 352 (6.6875 MiB) | **正式发布硬顶**（kernel+squashfs 跨度） |
| `CONTAINER_MAX_BYTES` | 8 060 928 | mtd firmware / 上传上限 |
| `ROOTFS_DATA_BUDGET_BYTES` | 1 048 576 | overlay 至少保留 1 MiB 规划 |

## 双层校验

| 层级 | 对象 | 门禁脚本 |
|------|------|----------|
| 分区硬顶 | `sysupgrade.bin` 文件 ≤ 8 060 928 | `build-openwrt-test.sh` |
| 生产跨度 | uImage+SquashFS 占用 ≤ 7 012 352 | `check-production-image-budget.py` |
| 上传包 | `.mp716upd` 容器 + payload 分别校验 | `check-mp716upd-artifact-size.py` → `check_mp716upd()` |

**禁止**修改 u-boot/config/factory 分区尺寸（`yunxm_mp716.mk` 仅 `IMAGE_SIZE := 7872k` 映射到 mtd3）。

## 当前 RELEASE 样本（1.0.11）

本机 `Desktop\MP716-1.0.11\test.mp716upd`（**宿主测量，2026-11-26**）：

| 指标 | 值 | 判定 |
|------|-----|------|
| 容器 | 6 947 629 B | PASS（< 8 060 928） |
| payload | 6 947 079 B | PASS |
| **flash_span** | **6 911 494 B** | PASS 硬顶；**WARN** 超过目标 6 815 744 |

```
test.mp716upd: warn: flash span 6911494 exceeds target 6815744
ok: container=6947629 payload=6947079 flash_span=6911494
```

**结论**：1.0.11 **可刷分区**，但距 6.5 MiB **目标仍有 ~96 KiB 优化空间**；未超过 6.6875 MiB 硬顶。

## CI 接入

- `scripts/build-openwrt-test.sh`：分区检查后加入 `check-production-image-budget.py`
- `scripts/package-ci-test.sh`：对 `test.mp716upd` 双脚本
- 可选 `--strict-target`：将超 **目标** 视为失败（发布前收紧）

## 构建体积优化方向（不删已声明功能）

1. **SquashFS**：审查最大占用包（`wpad-basic` ~648 KiB 已装 ROM，见实机 `du`）。
2. **Vue 产物**：仓库 `dist-openwrt` ~697 KiB；确保 tree-shake、勿把 dev map 打进设备。
3. **ucode 栈**：`/usr/share/mp716` 目标 ~221 KiB（实机）；合并重复诊断/实验文件前需评审。
4. **固件封装**：外层 manifest 保持 ≤8 KiB；避免重复嵌入密钥材料。

## 测试证据（宿主）

```text
pytest tests/integration/test_production_size_budget.py tests/integration/test_firmware_capacity_gate.py
→ 5 passed + 3 passed（2026-11-26）
```

## 未验证

- 下一版 squashfs 减包后实机 `sysupgrade -T` 跨度（需新镜像构建）
- `strict-target` 在 CI 全绿（当前 1.0.11 会 WARN 不下线）
