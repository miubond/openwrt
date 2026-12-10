# 原厂 014 网络迁移计划

1.0.1 只配置直接连接的 LAN，不能据此宣布具备完整路由功能。1.0.2 候选增加原厂实测的 VLAN、DHCP WAN、firewall4 和 nftables 版 UPnP。此文和构建成功均不代表新镜像已在设备启动。

## 原厂只读证据

2026-11-18 读取 `switch vlan dump`、交换机寄存器、接口状态和配置备份，无 Flash 写入：

| 项 | 测量值 |
|---|---|
| VLAN 1 | `1111-11`，端口 0、1、2、3、5、6 |
| VLAN 2 | `----1-1`，端口 4、6 |
| PVID 寄存器 0x40 / 0x44 / 0x48 | `0x1001` / `0x1001` / `0x1002` |
| 出站去标签寄存器 0x98 | `0x7f3f`，外部端口 0–5 去标签，CPU 6 保留标签 |
| 原厂 LAN / WAN | `br-lan`、`eth0.1` / DHCP `eth0.2`，WAN MTU 1499 |
| MAC | 原厂配置和运行接口与该设备 EEPROM 基础 MAC +2 / +3 一致 |

端口 5 按原厂保留 LAN 成员，但其物理用途未确认。LAN1–LAN4 标签与芯片端口的逐口对应仍为 TODO。端口角色依据本机测量，未直接套用 EVB 端口编号。

## 离线准备私有配置

在项目目录运行，输出目录必须尚不存在：

```sh
python3 scripts/plan-stock-migration.py /private/backup-current.tar.gz --output build/private-migration
```

工具不连接设备，不应用配置，不运行升级命令。输出：

- `migration.json`：记录白名单字段的数据，保留设备自己的 MAC、管理地址、Wi-Fi、DHCP、WAN、NTP、UPnP。
- `root-password.hash`：设备 root 哈希，后续首次启动时合并到新系统 shadow，保留其他系统账户。
- `mp716-stock-014-migration.tar.gz`：通过原厂 `sysupgrade -f` 携带的私有迁移归档，仅包含上述两个权限为 `0600` 的普通文件。请为每台设备重新生成归档。
- `migration-report.json`：不含密码，记录来源 SHA256、迁移范围、归档 SHA256 以及尚未应用的状态。

迁移程序内置于首迁固件，在生成板级配置之后、启动管理服务之前校验并导入白名单字段。内置程序验证两份输入并应用配置，成功后删除私有输入。通用镜像可独立构建，命令行首迁可用 `sysupgrade -f` 携带设备专用归档。完整原厂备份供恢复原厂时使用。

## 原厂网页首迁

原厂后台勾选「保留配置」时，3CF6 样本中的 `huayi_core` 调用默认的 `sysupgrade /tmp/firmware.img`，由原厂系统保存现有配置。取消勾选会调用 `sysupgrade -n /tmp/firmware.img`，新固件按出厂默认值启动。

支持网页首迁的通用镜像在解包前按原厂 UCI 标记识别这份归档。只把白名单中的普通文件转入私有目录，解析后复用现有迁移规则。旧系统里的可执行文件、完整账号表和原厂网络拓扑不会覆盖新系统。成功后清除暂存文件。网页路径无需分别为每台机器制作固件。

本地候选需分别验收原厂 CGI 接受镜像、实际写入、首启转换、管理地址、Wi-Fi 与原 root 密码。命令行的 `sysupgrade -T -f` 验证不覆盖原厂网页入口。

目前只转换实测的有线路由 + DHCP WAN 模式。检测到已启用的 VPN、QoS、DDNS、DMZ、端口转发、ACL 或不同 WAN 模式时拒绝生成，需补充适配。关闭的可选功能保留在原始备份，未宣称可用。原厂 WAN HTTP 管理若已开启，私有计划会保留 IPv4 TCP/80 例外；公共镜像保留上游 WAN 默认拒绝。

DNS/DHCP 服务参数采用白名单转换，旧系统的解析文件路径不直接沿用。原厂关闭 WAN ping 时，私有计划会关闭固定 firewall4 默认的 `Allow-Ping` 规则；首次启动脚本先核对规则名称，避免规则顺序改变时误改其他策略。

## 构建与验证

OpenWrt 使用固定提交的 `feeds.conf.default`，packages 固定为 `093d551675b1119a06ef224d419905e8d6b2af1a`。CI 显式校验 feed 提交与 `firewall4`、`miniupnpd-nftables`、`swconfig`、`dnsmasq` 配置及实际镜像内文件。[官方固定 feeds](https://github.com/openwrt/openwrt/blob/v25.12.6/feeds.conf.default)；[上游板级网络辅助函数](https://github.com/openwrt/openwrt/blob/v25.12.6/package/base-files/files/lib/functions/uci-defaults.sh)。

候选验收仍需新系统的接口、WAN DHCP、DNS、NAT 转发、VLAN 隔离、无线认证、UPnP 映射与关闭后的清理测试。后台“网络状态”仅显示运行状态，不把原厂状态当成新固件的实机结果。当前保持 `UNVERIFIED`，不执行刷写。

2026-11-18 隔离验证：在原厂路由器唯一的 `/tmp/mp716-plan-check.*` 目录运行固定上游的 board 配置辅助函数与 `config_generate`，所有 UCI 调用通过 `-c` / `-P` 指向该临时目录。原厂旧版 jshn 不支持 `-o`，测试副本仅将 JSON 输出改为等效的文件重定向。生成的 LAN VLAN 为 `0 1 2 3 5 6t`，WAN 为 `4 6t`；迁移 UCI 解析成功。前后 `/etc/config/*` 与 Bootloader/Config/Factory SHA256、boot_id 一致，临时目录已删除。本机备份与私有测试结果未上传到公共 CI。这不是候选内核、NAT 转发或 Wi-Fi 射频实测。
