# mp716-firmware

面向 MP716（YUNXM / HUAYI，MT7628、64 MiB RAM、8 MiB SPI NOR）的 OpenWrt 固件工程。仓库维护板级配置、镜像配方、Vue 3 固件管理后台、签名验证和 Fake MTD 测试。上游版本固定为 OpenWrt v25.12.6，精确提交见 [config/openwrt.commit](config/openwrt.commit)。

正式固件将 OpenWrt、Vue、Native API 和 VPN 打入同一个升级包。生产签名、Image Builder 快速构建和设备验收见 [固件与 Web 联合发布](docs/joint-firmware-release.md)。

3CF6 的 1.0.34 保留配置升级，以及纳入 1.0.35 的断网回执和首页状态修复，见 [3CF6 真机验收记录](docs/mp716-1.0.34-device-test.md)。

## 1.0.36 发布与 3CF6 验收

`MP716-1.0.36.bin` 由生产密钥签名，源码提交为 `3a1ceb16616e80559abc8a7aed2234188cb25759`。SHA-256 为 `47a0fdfbc17afc977b4fe5a323d230633c6512247a9beeb3e615fcf8bb628f20`。同一份 BIN 已通过原厂 014 格式检查和自研 1.0.35 的 MIPS 离线验签。原厂 014 网页刷写仍待真机验收。

2026-12-10，MP716-3CF6 通过自研后台验签并保留配置升级至 1.0.36。原管理地址 `192.168.199.1` 与原 Web、SSH 凭据可用。客户端连接原 Wi-Fi `MP716-3CF6` 后经 DHCP 获取地址，公网 HTTPS 访问正常。WAN 已连接，云端显示 1.0.36 在线，Agent 连续收到成功回执。

3CF6 在 1.0.35 热更后实测了四个 LAN 口全部断开的场景，确认旧 ARP 邻居记录不再计入有线在线。该修复已写入 1.0.36 固件。3CF6 升级至 1.0.36 并重启后，实测首页终端人数、首页列表和终端管理列表一致。

随后进行了外部重置。复查时电脑有线链路为 100 Mbps，原管理地址 `192.168.199.1` 无 ARP 和 HTTP 响应。重置后的 LAN 地址和 DHCP 状态待确认。

## 构建测试镜像

在有 OpenWrt 构建依赖的 Linux 主机上使用下列命令。Vue 构建按 `web/package-lock.json` 安装依赖，需 Node.js 22.12 或更新的 LTS。

```sh
npm ci --prefix web
npm run --prefix web build:openwrt
git init build/openwrt-source
git -C build/openwrt-source fetch --depth 1 https://github.com/openwrt/openwrt.git "$(cat config/openwrt.commit)"
git -C build/openwrt-source checkout --detach FETCH_HEAD
bash scripts/build-openwrt-test.sh --lan-candidate web/dist-openwrt \
    build/openwrt-source config/test-device.profile build/lan-candidate
```

RAM 镜像在另一份干净的同提交 checkout 中用 `--ram-web web/dist` 构建。它通过只读 SPI 分区读取无线校准数据，并保留串口 XMODEM 接收。两种镜像都启用直连测试用的单一 LAN，预期地址为 `192.168.1.1`，包含 MT7603 无线驱动和 WPA 软件包。无线 AP 需配置设备自己的 SSID、密码及区域，功能待实机验证。物理口及 WAN VLAN 映射待确认。候选镜像不会预装 RAM 测试公钥。

Gitea 的 `codex/mp716-firmware` 分支和 GitHub 的 `main` 分支使用同一套脚本构建 RAM 和 LAN 候选镜像，并生成同一个版本下载包。独立 RAM 和串口工作流分别产出单镜像下载包。实机证据和待验证项见 [硬件兼容性报告](docs/mp716-hardware-compatibility.md)。

### 版本下载包

从完整构建的 Actions 产物中下载 `mp716-<固件版本>-UNVERIFIED-<提交>`。压缩包内的布局如下：

```text
releases/1.0.0/targets/ramips/mt76x8/
  openwrt-25.12.6-ramips-mt76x8-yunxm_mp716-initramfs-kernel.bin
  openwrt-25.12.6-ramips-mt76x8-yunxm_mp716-squashfs-sysupgrade.bin
  sha256sums
  release-manifest.json
  README.txt
  configs/{initramfs,sysupgrade}/
  reports/{initramfs,sysupgrade}/
  reports/mp716-hardware-compatibility.md
  test-packages/
```

`config/firmware.version` 定义 MP716 固件版本和发布路径，`config/openwrt.version` 定义文件名中的上游版本。发布步骤按校验清单复制原始镜像，原生构建目录仍为 `bin/targets/ramips/mt76x8/`。在解压后的目标目录运行 `sha256sum -c sha256sums` 可校验全部交付文件。签名测试包沿用现有 Ed25519 格式与验证器，并与发布副本中的 sysupgrade 载荷比对。

此节的 CI 测试产物均标为 `UNVERIFIED`。initramfs 只用于 RAM 启动测试，sysupgrade 只作为候选，现有生产刷写门保持关闭。若 CI 失败，下载 `mp716-*-failure-*` 查阅日志与已生成的校验报告。

两个工作流在同一台自托管 runner 上以文件锁依次使用同一个 OpenWrt checkout。默认缓存位于 runner 系统用户的 `~/.cache/mp716-firmware`，也可用 `MP716_OPENWRT_CACHE_DIR` 指向专用持久磁盘。OpenWrt 提交、主机工具版本或构建脚本变化会使用新的缓存。每次构建清理上一种镜像的目标目录、配置覆盖层和 Web 测试公钥，保留下载、主机工具及 MIPS 交叉工具链。首次或迁移到另一台 runner 时需要预热缓存。

GitHub 托管 runner 在同一次任务内共享上述工具链缓存。Actions 摘要记录两种镜像的缓存状态和构建耗时。

当前版本可以在开发机上独立生成 `.mp716upd`、验证签名、模拟写入，并在模拟失败后按操作者给出的离线副本恢复。它不会写真实路由器 Flash，也不会在失败时自动回滚。

防变砖指严格校验、限制写入范围、减少升级风险，以及一条可重复的人工恢复路径。MP716 还没有验证过可靠的串口恢复，也没有 A/B 分区，所以不能把“失败后一定自动恢复”当成已有能力。

## 版本要分开记

| 项目 | 当前值 |
|---|---|
| 产品 | MP716 |
| 原厂软件（历史/救砖对照） | 014 |
| Web UI（`openwrt_system`） | 0.2.14 |
| 自研固件（`config/firmware.version`） | 1.0.35 |
| 实验室实机 | 3CF6 已完成 1.0.36 保留配置升级验收，外部重置后的管理连通性待确认 |
| 1.0.36 验收范围 | 自研后台已通过 3CF6 真机升级，原厂 014 已完成格式检查 |

## 本机验证

```text
python -m pip install -r packer/requirements.txt
python scripts/build_host.py
python tests/run_all.py
```

打包和校验：

```text
python packer/mp716_fwpack.py --help
python packer/mp716_fwverify.py --help
```

正式签名时，向 `scripts/release.sh` 提供设备已经信任的公钥副本（`--trusted-public-key`）及仓库外的配套私钥（`--private-key`）。公钥不匹配时不会生成升级包。硬件与恢复验收见 [生产验收](docs/production-acceptance.md)。

自研升级选型是 OpenWrt Chaos Calmer 15.05.1 的 sysupgrade 机制，加上 Shell/C 校验。第一阶段参考仓库是 `openwrt/chaos_calmer` 标签 `v15.05.1`。入口在 `integration/openwrt-package`。它不自写 `mtd write`，也不带 Go 或数据库服务。官方 15.05.1 内核是 3.18.23，设备是 3.10.108，所以不能把官方镜像或官方 sysupgrade 装进当前系统。平台文件默认 `unconfirmed`，准入文件默认 `closed`。兼容性结论见 `docs/mp716-hardware-compatibility.md`。

## 还不能做的事

- 原厂升级包 `HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin` 不在本工作区，参考 SHA-256 尚未核对。
- 当前路由器 firmware 分区副本已核对：8060928 字节，uImage 名称 `ZC-AP`，SquashFS 在 `0x12DB89`。这不是可写回的升级包。
- 原厂管理员 Cookie 的名字和服务端会话存储没有确认，CGI 默认 `auth.mode=deny`。
- 真实 MTD 后端没有实现，也没有加入构建。测试机安装要等第一阶段的打包、验签、模拟写入和人工恢复全部通过，并且串口与原厂固件恢复演练有记录之后再开始。
