# MP716 生产机在网配置标准

对「已在产线/在网服务」的路由器，管理面升级应按下列对齐（与 `upgrade-policy.uc` 一致）。

## 必须项

| 文件 | 生产值 |
|------|--------|
| `/etc/mp716-upgrade/upgrade-policy` | `production` |
| `/etc/mp716-upgrade/flash-gate` | `serial-recovery-verified`，或管理员明确授权后的 `operator-approved` |
| `/etc/mp716-upgrade/platform` | `confirmed` |
| `/etc/mp716/allow-flash-upgrade` | **不得存在** |
| `/etc/mp716-upgrade/upgrade.pub` | **RELEASE** 公钥（32 字节，与正式包成套） |
| `/etc/mp716-upgrade/production-release.sha256` | 已批准的设备发布公钥 SHA256 |
| `/etc/mp716-upgrade/recovery-policy` | 仅在管理员明确豁免恢复验收时设置为 `operator-waived` |

Web：`校验固件` + `开始升级`（两阶段）；无「实验室 / allow-flash」依赖。

## 部署

```powershell
npm run build:openwrt   # openwrt_system
$env:ROUTER_HOST = '<管理IP>'
.\scripts\deploy-admin.ps1 -ReleasePubPath 'path\to\release\upgrade.pub'
.\scripts\verify-production-runtime.ps1
```

## 打包供后台上传的升级包

在 Linux 构建机执行。设备档案须填写已确认的硬件修订，并使用设备当前**实际运行**的版本作为 `installed_custom_firmware`。设备已信任的发布公钥与签名私钥必须配套，私钥保存在仓库外。

```sh
python3 scripts/build-ota-update.py \
  --device-profile /path/to/installed-device.profile \
  --trusted-public-key /path/to/device-upgrade.pub \
  --private-key /path/outside/repository/release.priv \
  --output build/mp716-web-update
```

脚本使用 `config/firmware.version`，构建完整 Vue 后台和 OpenWrt sysupgrade 镜像，检查 ucode，把同一发布公钥打入镜像，再签出 `mp716-<版本>-update.mp716upd`。发布目录附有 SHA256 和离线验签结果。产物标记 `UNVERIFIED`，实际刷写仍以 [生产验收](production-acceptance.md) 为准。

在验收通过的设备上，从「高级设置 → 固件升级」选择输出的 `.mp716upd`，点击「校验固件」，随后保持「保留配置」勾选并点「开始升级」。重启核验通过后才算升级完成。

## 升级后保留

`/lib/upgrade/keep.d/mp716-admin` 保留设备档案、发布公钥及批准的指纹，并保留生产策略文件。可用 `sysupgrade -l` 核对。选择保留配置时沿用已登记的设备信息，运行版本以新镜像为准。

`deploy-admin.ps1` 推到 overlay 的 ucode / Web 不属于配置，任何刷写后都会回到新镜像自带版本；修复必须进全量镜像。

刷写在 CGI 返回「已提交」后由后台完成；失败原因写入 `/tmp/mp716-upgrade/apply-result.json`，经 `system/firmware-v2/status` 显示为 `FAILED`。

## 与 TEST 镜像默认差异

新镜像默认 `flash-gate=closed`。设备须在恢复和硬件验收通过后登记放行状态。CI 测试包使用测试设备档案与 CI 公钥。

## 验收脚本

| 场景 | 脚本 |
|------|------|
| 生产已开通刷写 | `verify-production-runtime.ps1` |
| 出厂前仅验签、无刷写 | `verify-production-closed-loop.ps1` |
