# 原厂 014 → 自研最新固件：登录与 SSH 约定

## 问题（1.0.37 / 1.0.38 及更早未修复链）

- 迁移仅把原厂 shadow **root** 写入新系统。
- 未配置 `rpcd.mp716_web` 时 Web 校验 **root**；用户持有的原厂 **网页 admin** 密码无法登录。
- SSH 为原厂 **root** 口令，与网页 admin 不一致。
- root 为空时 Web 可接受任意密码。

## 当前主分支修复（自 1.0.39 设计合入 unified-bin）

1. `98-mp716-014-migration`（`99-mp716-stock-014`）：将原厂 **admin** 写入 `rpcd.mp716_web`，**SSH root** 同步为同一哈希（用户已知的原厂网页密码）。
2. 原厂 admin 无效时：Web 用 `factory-web.sha512`；若存在 `factory-root.sha512` 则 SSH 用出厂 root。
3. `httpd.uc`：Web 账号无密码时拒绝登录。
4. `95-mp716-ssh-lan`：每次升级保证 **LAN SSH** 可用（默认仅 LAN，端口 22）。
5. `98-mp716-014-migration` 成功执行后写入 `/etc/mp716-upgrade/stock-014-migrated` 并调用 `mp716-migration-production-flash.sh`：在 **production** 策略下写入 `operator-approved` + `platform=confirmed` + 公钥 pin，升级页默认出现 **开始升级**（镜像出厂仍为 closed，仅 014 迁移动作开门）。
6. `97-mp716-admin-upgrade-retain`：刷入含该脚本的新固件后首启一次——同步 `keep.d`（上传时间、刷写门、网口校准等）、修正 P0=LAN1 旧网口表、若已有 `stock-014-migrated` 且 `flash-gate=closed` 则补开 production 刷写门。

## 适用路径

| 升级路径 | 重启后 Web | 重启后 SSH（LAN） | 上网 |
|----------|------------|-------------------|------|
| 原厂 014 **保配置** → 带本修复的**最新签名固件** | `admin` + **原厂网页密码** | `root` + **同一密码** | 迁移 LAN/WAN/Wi‑Fi；**固件升级页默认可刷写**（非仅验签），需现场验 WAN |
| 已在 1.0.37 / 1.0.38（未恢复出厂）再升最新 | **不自动**恢复原厂 admin | 沿用当前 shadow | 视配置而定 |
| 恢复出厂后再升最新 | `admin` + 出厂 Web 口令 | `root` + 出厂 root（若分文件） | 需重新配置或再迁 |

已在中间版本升上去的设备：**恢复出厂**或**串口**后再刷带本修复的固件；不要指望「再升一次」自动改回原厂网页密码。

## 现场验收清单

1. 原厂 014，LAN 连接，**保留配置**刷最新 `*.mp716upd` / sysupgrade（勿 `-n`）。
2. 重启后：
   - `GET /cgi-bin/mp716/auth/prelogin` 版本为待发版本号；
   - Web：`admin` + 原厂网页密码；
   - `ssh root@<lan-ip>` 同一密码；
   - `ping` 外网 / 业务所需连通性。
3. 失败：恢复出厂 → 再刷；仍失败走串口救砖文档。

## 自动化测试

```sh
python3 -m pytest tests/integration/test_stock_migration_credentials.py -q
```

MIPS 端到端见 `build/MP716-1.0.39-verification/check-1039-stock-web-login.sh`（可改版本号复用）。