# 从原厂 014 迁到 MP716 自研固件

**实验室实机状态（2026-11-23）：** 已通过自研 sysupgrade 完成从原厂 014 的迁移，当前运行为 **1.0.7** 整包（系统 + Vue + 原生 API）。原厂 Web/系统未并存；保留项与 Flash 边界见 [实机运行状态与原厂替换边界](mp716-device-runtime-state.md)。下文仍描述首次迁移包与后续升级包的**工程定义**，供未迁移设备与其它版本使用。

## 用同一个签名包准备 SSH 首迁

在电脑上使用正式发布的 `.mp716upd` 和已知可信的发布公钥。验签器检查型号、硬件修订、原厂版本、SHA256、sysupgrade 元数据和容量，再把原始载荷导出为新的 `.bin` 文件。输出目录须已存在，导出会拒绝覆盖同名文件。

```sh
python3 packer/mp716_fwverify.py MP716-1.0.18.mp716upd \
  --public-key /trusted/upgrade.pub \
  --profile config/production-device.profile \
  --extract-sysupgrade MP716-1.0.18-stock-014-sysupgrade.bin
```

`stock_014_compatibility=REQUIRES_SYSUPGRADE_TEST` 表示已完成离线准备。允许真机测试时，通过 SSH 暂存到原厂设备的 `/tmp`，核对 SHA256，再运行 `sysupgrade -T /tmp/MP716-1.0.18-stock-014-sysupgrade.bin`。需要保留配置时，使用 [原厂 014 配置迁移工具](stock-014-network-migration.md) 准备该设备自己的归档，再用同一镜像和归档执行 `sysupgrade -T -f`。2026-11-18 已经实测从原厂 014 走 SSH 路径迁移到 1.0.2。 [1.0.2 真机记录](mp716-1.0.2-device-test.md)

## 原厂网页首迁

原厂 014 的网页升级入口是 `cgi_stream.cgi?streamid=4`，随后执行 `huayi-reset upgrade`。它不接受 OpenWrt 25.12.6 的 sysupgrade 镜像，也不接受把 `factory-mtd-from-device.bin` 重新封起来的文件。

首次安装要单独设计，并且只在这些条件都有记录之后才能做：

- 原厂升级包和分区副本的封装差异已经对照完
- `huayi-reset` 与设备上的 `platform.sh` 已经只读入库
- 串口可以把原厂 014 刷回并启动
- 镜像标记为 TEST，不标记为 RELEASE

这份首次包不写 Bootloader、Config 和 Factory。它也不能由 MT7628 EVB 的 BIN 改名得到。

## 自研后台升级

设备已经跑在自研系统上之后，后续版本才走官方 `sysupgrade`。命令不带 `-F`。未显式要求保留配置时使用 `-n`。写入目标只限 `firmware`。`rootfs_data` 在这个分区内部，不能把整份旧分区副本当作新镜像。

完成生产登记的设备可通过自研后台直接使用正式 `.mp716upd`。设备端校验发布签名和升级策略后，由 `mp716-sysupgrade` 将镜像交给 OpenWrt 的 `sysupgrade`。
