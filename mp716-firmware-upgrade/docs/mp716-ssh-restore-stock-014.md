# MP716：SSH 恢复原厂 014

适用于实验室设备（默认 `192.168.199.1`）在**自研 OpenWrt 已启动、SSH 可登录**时，写回华翼原厂 **014** 升级包。不经过自研 Web 升级（`.mp716upd`），也不接受分区 dump 冒充升级包。

**Agent Skill（下次优先读）：** 仓库 `.cursor/skills/mp716-ssh-restore-stock-014/SKILL.md`

双向闭环总览见 [mp716-bidirectional-migration-program.md](mp716-bidirectional-migration-program.md)。

## 镜像

| 项 | 值 |
|----|-----|
| 文件 | `HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin` |
| 大小 | 6,815,748 |
| SHA-256 | `28b9a075a5e298159a0a49b5372659d264a8cf686c8171ef2d7dff8320e02733` |
| 审计 | `python packer/audit_vendor_image.py <路径>` → `HASH_MATCHED` |

勿使用 `factory-mtd-from-device.bin`（8060928 字节分区副本）。见 [firmware-format.md](firmware-format.md)。

## Flash 范围

仅 **firmware** 分区（DTS `0x50000` / 长度 `0x7b0000`）。u-boot、config、factory 保持只读。命令使用 MTD **标签** `firmware`，不用猜 mtd 编号（实机常为 `mtd3`）。

```sh
sync
mtd -r write /tmp/stock014.bin firmware
```

`-r` 成功后自动重启。

## Windows 操作摘要

1. 有线 LAN，`ping` 通管理地址。
2. 环境变量：`ROUTER_SSH_PASSWORD`（及可选 `ROUTER_SSH_HOSTKEY`）。
3. PuTTY `plink` / `pscp` 上传 `014.bin` 到 `/tmp/stock014.bin`，`sha256sum` 与上表一致。
4. 写前 `dd if=/dev/mtd3` 备份并拉到 PC（文件名建议 `MP716-firmware-backup-before-014-<时间>.bin`）。
5. 执行 `mtd -r write`；断线后用 HTTP 验收。

可执行脚本（需用户确认密码）：

```powershell
powershell -ExecutionPolicy Bypass -File ..\.cursor\skills\mp716-ssh-restore-stock-014\scripts\restore-stock-014.ps1 `
  -StockPath 'C:\Users\dev\Downloads\HUAYI_ZC-AP_MT7628DA_spi_8M64M_None_014_2024-11-13.bin'
```

`-WhatIf`：只审计 + 备份，不写 Flash。

## 刷后预期

- 管理页为原厂 **React**（`/static/js/…`），`/cgi-bin/mp716/` **404**。
- 原厂后台可用网页管理员账号登录。LAN 的 SSH 22 端口可能没有监听，原厂 root 口令可能与网页 admin 口令不同。通过原厂 Telnet 启动临时 SSH 的条件见下文。
- 管理 IP 可能仍为迁移后的 `192.168.199.1/24`，视刷前配置而定。

## 原厂 014：LAN Telnet 与临时 SSH（操作流程）

刷回 **014** 后常见状态：**HTTP 原厂 React**、`/cgi-bin/mp716/` **404**、**TCP 23 开放**、**TCP 22 不监听**（且无 `/usr/sbin/dropbear`）。维护入口以 **Telnet** 为主；需要 `scp`/`plink` 时再按下面步骤 **临时** 起 LAN SSH。

实验室默认地址 **`192.168.199.1`**；其他设备以网页显示的 LAN IP 为准。Telnet **明文传口令**，仅在受控直连 LAN 使用。

### 流程总览

```text
PC 有线 LAN → 探测 23/22 → Telnet root 登录 → 核对 014
    →（可选）上传 mipsel dropbearmulti → 临时监听 LAN:22
    → PC ssh 验收 → cleanup 停服务
```

### 1. PC 接网与端口探测

1. 网线接路由器 **LAN**，PC 获取同网段地址（例 `192.168.199.x/24`）。
2. `ping` 管理 IP；浏览器打开 `http://<ip>/` 确认版本 **014**、产品 **ZC-AP**。
3. 探测端口（PowerShell）：

```powershell
Test-NetConnection -ComputerName 192.168.199.1 -Port 23
Test-NetConnection -ComputerName 192.168.199.1 -Port 22
```

预期：23 **成功**；刚刷回的 014 上 22 **常为失败**。

### 2. Telnet 登录

**交互：**

```text
telnet 192.168.199.1
```

出现 `ROUTE login:` 后输入 **`root`**，出现 `Password:` 后输入 **当前设备的 root 口令**。

| 场景 | root 口令 |
|------|-----------|
| 未改账号、出厂状态 | 厂商提供的 **原厂 root**（常与网页 `admin` **不同**） |
| 已导入含 `etc/shadow` 的备份，或将 root 改为与网页一致 | 常与网页相同；实验室 **2026-12-11** 在导入改密备份后为 **`admin`** |

登录成功会出现 BusyBox banner、`Product: ZC-AP`、`Version: 014`、`root@ROUTE:~#`。

**验收命令（Telnet 内）：**

```sh
id -u                    # 应为 0
cat /etc/openwrt_version # 014
ip -4 addr show br-lan   # 含管理 IP
netstat -tlnp | grep -E ':22|:23'
```

首次连接可能看到提示：`Use 'passwd' to set your login password` / `this will disable telnet and enable SSH` — 若在 shell 执行 **`passwd`** 并设置 root 密码，厂商逻辑可能 **关闭 Telnet、启用持久 SSH**（是否重启后仍保留需实机确认）。

**PC 非交互（可选）：**

```powershell
python mp716-firmware-upgrade/scripts/lab/telnet-run.py 192.168.199.1 "<root口令>" id "cat /etc/openwrt_version"
```

（Python 3.13+ 无标准库 `telnetlib`，故用此脚本。）

### 3. 临时 LAN SSH（22 未监听时）

部分 014 镜像带 **`/etc/ssh-local/dropbearmulti`**（另一台摸底机曾监听 `192.168.199.1:22`）。**刷回 014 的实验室机（2026-12-11）** 闪存内 **无** `dropbear`/`/etc/ssh-local`，须从 **已审计的 mipsel `dropbearmulti`** 拷入 `/tmp`（OpenWrt 构建产物，或曾带 `ssh-local` 的设备上只读复制）。

**路由器（Telnet 会话内）概要：**

1. 确认 `22` 未占用；`df /tmp` 为 tmpfs。
2. 将 `dropbearmulti` 放到 `/tmp/.../dropbearmulti`，`chmod 700`。
3. 生成 **临时** ed25519 主机钥，**仅绑定** `br-lan` 与 LAN IP：`dropbear … -l br-lan -p <LAN_IP>:22`（禁用转发：`-j -k`）。
4. 启动 **约 15 分钟** 看门狗，超时或执行 `cleanup.sh` 时杀掉监听进程并删除 `/tmp` 工作目录。

仓库提供生成器（在 PC 编辑 `DROPBEAR_SRC` 路径后，把脚本内容经 Telnet 粘贴执行，或先 `scp` 到 `/tmp`）：

- `scripts/lab/stock-014-temp-lan-ssh.sh` — 写出 `WORKDIR`、`supervisor.sh`、`cleanup.sh` 并打印后续命令。

**2026-12-01 MP716-3CF6** 与 **2026-12-11 实验室** 使用同一监督逻辑：工作目录形如 `/tmp/mp716-ssh-test-<id>/`，`supervisor.sh` 后台运行，`public.txt` 为临时主机公钥。

**PC 侧 SSH：**

```powershell
ssh-keygen -R 192.168.199.1
# 从路由器 cat $WORKDIR/public.txt，用其中的 ed25519 行做 StrictHostKeyChecking
ssh -o StrictHostKeyChecking=yes root@192.168.199.1
```

SSH 口令与 Telnet **相同**（均为 root 的 shadow）。

**结束：**

```sh
/bin/sh /tmp/mp716-ssh-test-*/cleanup.sh
```

复测 `22` 应恢复为未监听（除非已用 `passwd` 打开厂商 SSH）。

### 4. 与「刷回 014」的关系

| 方向 | 入口 |
|------|------|
| 自研 → 原厂 014 | 自研运行时 **SSH 22** + `mtd write`（本文档前半） |
| 原厂 014 维护 | **Telnet 23**；临时 **SSH** 按本节 |
| 原厂 → 自研 | 原厂页上传签名固件 / `factory-install`，见 [mp716-oem-stock-login-upgrade.md](mp716-oem-stock-login-upgrade.md) |

### 实机记录

| 日期 | 设备 | Telnet | 临时 SSH | 备注 |
|------|------|--------|----------|------|
| 2026-12-01 | MP716-3CF6 | root 口令 OK | 启动/登录/清理通过 | 当时仍有自研上下文证据目录 `build/telnet-ssh-test/`（未入库） |
| 2026-12-11 上午 | 实验室 | 23 开放，多次 root 失败 | 未做 | 口令未与备份对齐 |
| 2026-12-11 下午 | 实验室 `192.168.199.1` MAC `00:1C:A3:36:43:51` | **`root`/`admin` 成功** | 监督脚本已在 `/tmp/mp716-ssh-test-*` 验收 | 导入改密备份后；`22` 由临时 dropbear 监听 |

网页导出常含 `etc/config/huayi_telnet`，不一定含 Dropbear；**网页菜单未必有 SSH 开关**，以 `netstat`/`ss` 为准。

同日，用户报告可以登录 Telnet 后再次复验。已确认原厂 `root` 登录成功，并临时启动了仅绑定 `br-lan` 的 `192.168.199.1:22` SSH 服务。电脑使用从 Telnet 控制台读取的主机公钥验证 SSH 登录，回读 UID 为 `0`、固件版本为 `014`。本次自动清理计时为 900 秒，过程未导入备份、未改密码、未写入 Flash。

随后将审计过的 Dropbear 安装到可写配置层，配置为开机启动，仅绑定 `br-lan` 的 `192.168.199.1:22`。已验证开机入口和实际 SSH 登录，并回读原厂 `014`。未刷写固件，未重启，冷启动后服务状态仍待实测。WAN SSH 应单独绑定 WAN 接口，使用独立公钥并限制允许的来源网段。

## 2026-12-11 实机记录

| 步骤 | 结果 |
|------|------|
| 014.bin 审计 | `HASH_MATCHED` |
| 写前备份 | `C:\Users\dev\Downloads\MP716-firmware-backup-before-014-20261211-092545.bin`，SHA-256 `eea72c90f01e009ac934dcdaa2b2d000d2f5bf60390ae5a91cb6d2a6a9b6b5db` |
| `mtd -r write /tmp/stock014.bin firmware` | 设备重启；HTTP 已切回原厂界面 |
| 刷后 SSH :22 | 连续探测未开放 |

回滚自研：在 SSH 仍可用的自研系统上，对写前 8060928 备份执行同类 `mtd write`；或刷签名 `.mp716upd`（见 [release-hardware-closed-loop.md](release-hardware-closed-loop.md)）。

## 风险

刷写运行中系统、中途掉电可能变砖；串口救砖见 [recovery-plan.md](recovery-plan.md)、[release-hardware-closed-loop.md](release-hardware-closed-loop.md)。未经明确授权不得对生产机执行。
