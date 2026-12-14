# MP716 固件与 Web 联合发布

正式签名流程默认生成一份 `MP716-<version>.bin` 供双入口验收。镜像包含完整的 MP716 OpenWrt 系统，根文件系统内集成 Vue、CGI、ucode Native API、VPN、签名验证和升级服务。两个入口验收使用同一份文件，核对清单中的 `customer_upgrade_sha256`。真机验收通过后才用它替代现有发布包。

## GitHub Actions

| 工作流 | 用途 | 产物 |
| --- | --- | --- |
| MP716 Web Package | 独立构建和测试, 无需编译 OpenWrt | Web ZIP、清单和日志 |
| MP716 Firmware Package 默认 | 编译完整固件并执行 CI 验证 | Sysupgrade、initramfs、测试签名包 |
| MP716 Firmware Package `production=true` | 编译并检查系统和 RAM 镜像，签名一份双入口 BIN | 单文件 BIN 候选、独立的内部镜像和校验清单 |
| MP716 Firmware Package Image Builder | 复用已编译的 MP716 内核和本地软件包，重打完整 sysupgrade | 内部 sysupgrade、测试签名升级包和检查报告 |

生产签名使用 GitHub 的 `mp716-production` 环境。仓库变量 `MP716_RELEASE_PUBLIC_KEY_HEX` 是已生产登记的 32 字节 Ed25519 公钥的 64 位十六进制编码。环境密钥 `MP716_RELEASE_PRIVATE_KEY_B64` 是同一密钥对的现有 Ed25519 私钥文件的 Base64 内容。签名脚本要求密钥与两个镜像中内置的公钥一致，然后对生成的容器独立离线验签。编译任务只接触公钥。

私钥需要保留在本机时，用 `production=true` 和 `offline_signing=true` 构建，只传递 `release_public_key_hex`。下载 `mp716-production-inputs-<commit>`，在同一 Git 提交的干净固件工作区解压，再调用同一个签名入口：

```sh
python3 scripts/stage-production-release.py --inputs build/sign-inputs \
  --public-key /path/outside/repo/upgrade.pub --private-key /path/outside/repo/release.priv \
  --output build/production-release
```

需要给仍只识别 `MP716UPD` 的存量固件签过渡包时，单独选择 `legacy_mp716upd=true`。签名输入中的 `release-request.json` 记录所选格式、固件版本和源码提交。离线签名自动沿用归档记录，格式与构建请求冲突时会停止。以前生成的归档继续在其对应的构建提交上按当时的命令签名。

完整构建复用仓库记录的 `openwrt_system` 提交快照。修改前端后，先在其源仓库提交，再执行 `scripts/sync-web-reference.py --source <checkout>` 导出快照。CI 校验文件哈希和源码树哈希，运行 `npm run build:openwrt`，通过 `stage.py --web-dist` 集成到根文件系统。快照兼容 `mp716-native/v1`。支持 WireGuard 客户端。WireGuard 服务端不在当前契约中。

固件构建会核对 `/www/index.html`、`/www/mp716/` 的文件及哈希，以及 Native API、CGI、升级服务、VPN 配置和依赖。目标 ucode 使用镜像自身的 MIPS 解释器在 CI 编译检查。容量按 8 MiB 芯片和 7,872 KiB firmware 分区计算，以 64 KiB 擦除块对齐，至少留 1 MiB 给 `rootfs_data`。

## 构建速度

纯 Web 提交由独立 Web Package 验证。需要完整验收或正式签名时，手动运行 Firmware Package。正式构建、普通测试和 Image Builder 各有自己的并发组，正式构建可排队完成。

全量构建保留 LAN 和 RAM 的独立镜像检查，使用固定 OpenWrt 版本的 `ccache` 复用编译结果。GitHub 配置 512 MiB 编译缓存和编译器内容校验。任务摘要列出两种镜像的用时和各自的缓存命中情况。首次运行需要填充缓存，同一分支的后续构建可据实测比较。 [OpenWrt 编译缓存](https://github.com/openwrt/openwrt/blob/v25.12.6/rules.mk#L320-L327) [GitHub 缓存范围](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#restrictions-for-accessing-a-cache)

历史 `46602919948` 两轮均命中工具链缓存，LAN 和 RAM 分别耗时约 42 分钟和 20 分钟。历史 Image Builder `46370574342` 的任务耗时 72 秒，仅生成 LAN 测试包。 [全量构建记录](https://github.com/miubond/openwrt/actions/runs/46602919948) [快速构建记录](https://github.com/miubond/openwrt/actions/runs/46370574342)

## 产物

- `MP716-<version>.bin` 是双入口候选的唯一上传文件。
- `MP716-<version>-sysupgrade.bin` 供内部研发和系统验证。
- `MP716-<version>-initramfs.bin` 供 RAM 启动验证。
- `SHA256SUMS` 和 `build-manifest.json` 记录校验值、字节数、固件和 Web 提交、API 版本、内核及验收状态。

升级包归档只包含 `MP716-<version>.bin`。内部归档包含内部镜像和校验清单。将两个归档解压到同一目录后执行 `sha256sum -c SHA256SUMS`。

## Image Builder

非生产场景下，**MP716 Firmware Package** 在 push 时默认导出 standalone Image Builder（`mp716-imagebuilder-<run_id>`），并上传固定名称制品 **`mp716-imagebuilder-registry`**（含 `run_id` 与 `imagebuilder-manifest.json` 的 `manifest_sha256`）。**MP716 Fast Firmware Package** 在未配置仓库变量时，会通过 `resolve-imagebuilder-baseline.py` 自动解析最新 registry。

| 路径 | 行为 |
| --- | --- |
| 全量 Firmware Package（push，非 production） | 编译 LAN+RAM，导出 Image Builder + registry |
| MP716 Firmware Package（`lan_only`） | 全量 OpenWrt 门禁但跳过 RAM；`MP716_CI_SKIP_RAM=1` |
| Fast Firmware Package（默认 `lan_only`） | 仅 Web + Image Builder 重打 LAN sysupgrade；`MP716_FAST_SKIP_RAM=1` 跳过 initramfs |
| Fast Firmware Package（`lan_only=false`） | 在 Image Builder 基线上再增量编译 RAM initramfs |
| Firmware Package `imagebuilder_run` 快捷任务 | 使用已上传的 Image Builder tarball，默认同样仅验 LAN 独立升级路径 |

`build-imagebuilder.sh` 末尾会运行 `verify-imagebuilder-standalone.py`，确认 joint 检查、VPN、ucode、离线 `mp716upd` 验签与 sysupgrade 产物齐全（`hardware_acceptance` 仍为 **UNVERIFIED**）。可选仓库变量 `MP716_IMAGEBUILDER_RUN_ID` / `MP716_IMAGEBUILDER_MANIFEST_SHA256` 用于钉死基线；未设置时以 registry 最新项为准。

OpenWrt Image Builder 不打包编译进内核的 initramfs。需要同版本 RAM 镜像或正式签名产物时，运行全量固件工作流，或在 Fast 工作流关闭 `lan_only`。

## 配置保留和真机验收

1.0.28 候选的 SHA256、单机 Wi-Fi 结果和双入口待验收项见 [版本验收记录](mp716-1.0.28-release-and-acceptance.md)。无线验收需用客户端主动扫描 SSID、核对 BSSID、获取 DHCP 地址并访问管理页。

升级白名单位于 `integration/ram-web/mp716-config.allow`。保留 Wi-Fi、LAN、WAN、DHCP、管理员登录、VPN 和已有生产登记等配置。旧 Web、CGI、ucode、运行状态和 `sysupgrade.conf` 不进入升级归档。从旧版本升级时，新固件的 preinit 同样过滤旧适配器生成的归档。

使用独立 MP716 验收机，保存可恢复的配置和恢复路径后验证以下场景。每项核对 Web 首页、登录、Native API、固件页和声明支持的 VPN 功能。记录升级包的 SHA256 和实际设备版本。

| 场景 | 验收条件 |
| --- | --- |
| 保留配置升级 | 原管理地址、Wi-Fi、WAN、登录和 VPN 配置保留。新 Web 和 API 可用，旧运行文件没有从归档恢复。 |
| 不保留配置升级 | 配置回到镜像默认值；从有线 LAN 获取默认地址后可以打开新版 Web。升级结果能确认启动的是新版本。 |
| 恢复出厂设置 | 配置清空后重启仍能通过有线 LAN 访问新版 Web 和 Native API。无需安装 Web Package。 |

未配置初始密码的镜像在不保留配置升级或恢复出厂后，从有线 LAN 进入 Web 创建管理员密码。初始化期间无线保持默认关闭。

生产构建可通过 `MP716_FACTORY_ROOT_PASSWORD_HASH` 和 `MP716_FACTORY_WEB_PASSWORD_HASH` 分别提供 SSH root 和 Web 管理员的 SHA-512 crypt 哈希。本地构建从环境变量取值，GitHub 正式构建与离线签名构建从同名 Actions Secrets 取值。固件在全新安装、清除配置升级或恢复出厂时初始化尚未设置的凭据。配置了独立 Web 密码的设备，从后台修改管理员密码会更新 Web 凭据。保留配置升级或原厂 014 迁移成功后，沿用设备已有的登录凭据。初始密码镜像按私有部署管理。

从原厂 014 **保配置**升级到带迁移修复的发布包时，Web 使用 `admin` + 原厂网页密码，SSH `root` 与之一致；已在 1.0.37 / 1.0.38 升上去的设备不会自动恢复原厂网页密码。路径说明与验收清单见 [原厂 014 登录迁移](mp716-oem-stock-login-upgrade.md)。

正式签名与设备刷写放行是独立检查。未登记的设备使用镜像的默认校验模式。保留配置时保留已有设备登记。不保留配置或恢复出厂后，若需启用设备刷写，按现行设备登记流程处理。自动构建将真机状态记录为 `UNVERIFIED`。
