# MP716 固件构建缓存与性能验证

## 历史冷构建

历史运行 48532518457 的镜像阶段耗时 56 分 03 秒。LAN 耗时 2691.498 秒，首次使用的工具链缓存未命中。RAM 耗时 649.809 秒，复用了同一 runner 上已验证的工具链。

1.0.37 和 1.0.38 的工具链缓存键相同，缓存 API 显示归属不同发布分支。1.0.38 的日志先记录未命中，随后成功保存 2,337,839,782 字节的工具链缓存。GitHub Actions 无法从兄弟分支恢复缓存。同键跨分支冷启动有直接证据，缓存容量驱逐和过期没有直接证据。稳定构建分支可复用本分支的缓存，默认分支保存的缓存可供后续发布分支恢复。[历史运行](https://github.com/miubond/openwrt/actions/runs/48532518457) · [GitHub 缓存的分支作用域](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#restrictions-for-accessing-a-cache)

当时 ccache 的 512 MiB 配额接近用满。LAN 日志记录 2,312/20,826 次命中，RAM 日志记录 5,601/31,277 次命中。当时编译阶段外还有缓存上传时间，评估加速时一并计入。

## 缓存与失效条件

| 层 | 身份及校验 |
|---|---|
| 下载 | 独立的 OpenWrt 下载目录，OpenWrt 使用包配方的哈希校验源文件。 |
| 工具链 | GitHub 和本地用同一指纹。指纹涵盖锁定的 OpenWrt 和 packages feed、GCC 14.3.0、Binutils 2.44、mipsel_24kc/musl、主机 ABI、绝对路径和 host squashfs 补丁。恢复后用交叉编译器链接样本，核对 ELF32、LSB、MIPS32r2 和工具版本。 |
| ccache | 独立目录。匹配编译器内容，按工具链指纹恢复。GitHub 按周生成新的保存键，记录命中统计与已保存大小。 |
| 固件基线 | runner 本地保留两个编译配置，LAN 和 RAM 分别校验，通过后生成基线标记。两个配置复用主机工具、交叉编译器、下载目录和 ccache。 |

固定任一 Web 源码或普通固件版本的变化均不会改变工具链指纹。DTS、内核或软件包配方发生变化时，重建受影响配置的目标状态，继续检验可复用的主机工具链。

GitHub 构建报告记录恢复动作、保存结果、当前分支和默认分支可见的缓存条目、字节数及最后访问时间。保留期和用量以仓库策略及 API 为准。精确恢复命中但内部检查无效时，编译阶段会重建。GitHub 缓存键不可原地覆盖，确认旧条目失效后再清理对应的缓存条目。

## 构建入口

| 模式 | 用途 |
|---|---|
| `web-only` | 运行 Vitest、TypeScript、Vite 和 Web 资源校验，可输出 Web ZIP。 |
| `fast-firmware` | 要求两套已验证的兼容基线。重新暂存 Web 与运行时文件、组装并校验 LAN 和 RAM。 |
| `incremental` | 基线兼容时，由 OpenWrt 的依赖关系重建发生变化的 MP716 本地软件包，再组装两套镜像。 |
| `full-build` | 使用独立缓存根目录实施冷构建，执行两套镜像的相同验收。 |

`auto` 在每个配置中根据源码依赖与已验证基线决定是否复用。Vue 和运行时 ucode 不会触发内核重新编译。Agent 源码变更会使 MP716 软件包重新编译。DTS、内核或软件包配置变更需要重新构建目标配置。

需要持续复用基线的自托管 runner 可设置 `MP716_KEEP_BASELINE=1`。单次 GitHub 托管 runner 使用可恢复的工具链、下载和 ccache。保留两套目标编译目录前应测量磁盘，历史本地工具链和单套构建目录合计超过 12 GiB。

GitHub 和 Gitea 日常构建会保存通过检查的 LAN sysupgrade、RAM initramfs 及报告。RAM Web 配置关闭 SquashFS，构建门禁要求恰好一份 initramfs。原厂首装测试、WireGuard 模块导出、版本化目录和测试容器上传默认关闭，可通过 `factory_install_014`、`export_wireguard_ram`、`publish_layout` 和 `upload_test_container` 分别开启。WireGuard 模块只在 LAN 检查完成后导出一次。正式统一 BIN 签名流程仍包含原厂格式校验。

仅改打包器或主机脚本时，Gitea 的 `build_only` 仍执行主机测试并上传合成载荷的验签结果。仅改 Web 可运行 `web-only`，不执行固件 `make`。串口 RX 救援镜像继续使用独立流程。

## 成品检查

LAN SquashFS 和 RAM 内嵌 CPIO 都检查 Native API、Vue、Agent、VPN、首次启动脚本、Web 和 SSH 恢复入口、配置事务、升级互斥、RESET 与应急恢复组件。实际镜像中的 APK 安装数据库用于记录软件包及版本，并阻止容器或编译工具进入固件。LAN 另行检查受保护分区、容量、Overlay 预算与签名；RAM 检查成品 uImage CRC32、真实嵌入的 CPIO、固件版本及 Vue 资源哈希。

正式签名步骤绑定当前源代码、镜像及其检查结果，并验证统一 BIN 的原厂 014 格式和 Ed25519 签名。历史 LAN Image Builder 入口只用于独立测试。所有正式验收仍须完成原厂 014 双向升级及恢复验证。实机状态为 `UNVERIFIED`。

## GitHub Actions 缓存审计与快速路径

- 恢复后执行 `scripts/audit-toolchain-cache.sh`，结果写入 `toolchain-cache-audit.json` 并并入 `cache-hit-report.json`（以 `verified=1` / `reason=validated` 为准，不单信 `cache-hit`）。
- 工具链缓存 v3 另含 LAN/RAM `baseline-*` 与 `target-*_{lan,ram}` 树，供同一次及后续 job 增量编 RAM、避免重复编 host/toolchain。
- 分阶段耗时见 `build-timing-report.json` 内 `openwrt_phases`（Host Tools / Toolchain / Kernel / Packages / Image）。
- 快速工作流：`.github/workflows/mp716-fast-firmware.yml`；编排脚本 `scripts/build-fast-firmware-package.sh`（LAN=Image Builder，RAM=同门禁 OpenWrt 增量）。

## 为什么经常冷编（~45 分钟）与如何压到 5～10 分钟

托管 `ubuntu-24.04` runner 为 4 核。工具链缓存未命中时，Host Tools + MIPS GCC 14.3/musl + Linux 6.12 + 全包约 **45 分钟**（历史 LAN 单段 **2691 s**，RAM 在同 job 内再 **~650 s**）。除编译外，恢复/打包 **mp716-toolchain-v3**（约 2～4 GB）与 **ccache**（工作流 `CCACHE_MAXSIZE=1Gi`）通常再占 **5～10 分钟**。

| 因素 | 说明 |
|---|---|
| 分支隔离 | 兄弟分支不能互读 Actions 缓存；仅 **默认分支** 写入的条目可被功能分支恢复。换发布分支首次跑常整包 miss。 |
| v3 键与体积 | 指纹 `scripts/openwrt-cache-key.sh` → `mp716-toolchain-v3-*`；v3 另缓存 `target-mipsel_24kc_musl_{lan,ram}`，首跑必冷编，单份更大，易顶 **仓库 10 GB** 总缓存被驱逐。 |
| LAN+RAM 串行 | 全量 job `Build and verify LAN and RAM images` 先 LAN 再 RAM，未拆并行 job。 |
| 走全量而非 Fast | 改内核/DTS/overlay/feed 锁或 `build-openwrt-*.sh` 会令 `mp716-fast-build-plan.py` 要求全量；仅 Web/ucode/迁移脚本应走 Fast。 |

### 立刻 5～10 分钟（改 Web / admin / 迁移脚本）

1. **种子 Image Builder（一次性）**
   - 在 **main** 跑通一次 **MP716 Firmware Package**（工具链命中后约 20～30 分钟亦可接受）。
   - **Push** 触发的全量构建默认 `MP716_EXPORT_IMAGEBUILDER=1`（会上传 `mp716-imagebuilder-*` 与 registry）。
   - **手动 dispatch** 需勾选 **export_imagebuilder**，否则不产出新 IB 包。
2. **钉基线（推荐）**
   在该次 run 的制品里取 `imagebuilder-manifest.json` 的 SHA256 与 **run id**，写入仓库 **Settings → Variables**：
   `MP716_IMAGEBUILDER_RUN_ID`、`MP716_IMAGEBUILDER_MANIFEST_SHA256`（见 `joint-firmware-release.md`）。
   未设变量时 Fast 工作流会调用 `resolve-imagebuilder-baseline.py` 用 registry 里**最新** IB，可用但不可复现。
3. **日常**
   改 `web/`、`integration/ram-web/`（除 DTS/dhcp 等强制全量路径）、多数 `scripts/` 时：跑 **MP716 Fast Firmware Package**（push 路径匹配时自动触发；或 workflow_dispatch，默认 **lan_only** 可跳过 RAM）。
4. **全量 workflow 内的快捷路径**
   也可在 **MP716 Firmware Package** 填写 `imagebuilder_run` + `imagebuilder_sha256`，走 `imagebuilder` job（与独立 Fast 工作流类似）。

### 让全量构建稳定命中 v3 缓存

- 在 **main** 完成一次成功全量并 **save** `mp716-toolchain-v3-*`，后续功能分支继承。
- **Actions → Caches** 删除已失效的 **v1/v2** 大条目，给 v3 留额度。
- 合入 PR 更换 v3 键或扩大缓存路径后，**第一次**必然冷编，属预期。

### 全量 workflow 开关（`mp716-firmware.yml` workflow_dispatch）

| 输入 | 作用 |
|---|---|
| `lan_only` | 只编 LAN sysupgrade，写 `ram-images/fast-path-skip.json`，约省 RAM ~11 分钟；不可与 `production` 联用。 |
| `parallel_lan_ram` | `package-prepare` + 矩阵并行编 LAN/RAM，墙钟约 `max(LAN, RAM)`；**不写回** `mp716-toolchain-v3`（避免多 runner 争用缓存目录）；仅内部 UNVERIFIED。 |

串行全量（默认）仍负责在 **main** 上刷新 v3 工具链缓存。  

本地/自建机（如实验室远程 8 核）无 GitHub 分支缓存限制，但仍受磁盘与是否保留 `MP716_KEEP_BASELINE` 影响；冷编总时长与核数、磁盘相关，不必与 4 核托管 runner 的 45 分钟对齐。

## 七组性能对照

在隔离的、具有足够空间的 Git 检出中运行 `python3 scripts/benchmark-firmware.py --isolated-checkout --output <新目录>`。脚本依次执行冷构建、相同源码、单个 Vue 页面、ucode、Agent、DTS 和软件包配置七种情形。每次使用测试密钥生成统一格式包并离线验签。测试盘独立，源码变体在每组结束后恢复。

每组保存总耗时、镜像各阶段耗时、缓存数据、重编译记录、成品包清单、容量以及签名和镜像校验结果。执行状态以输出目录下的 `benchmark-summary.json` 和各组报告为准。
