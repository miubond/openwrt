'use strict';
import { open } from 'fs';
import { factory_recovery_enabled, firmware_flash_allowed, upgrade_policy } from '/usr/share/mp716/upgrade-policy.uc';
import { firmware_job_busy } from '/usr/share/mp716/firmware-job.uc';
import { apply_firmware_job } from '/usr/share/mp716/firmware-apply.uc';
import { firmware_version } from '/usr/share/mp716/build-meta.uc';

const AUDIT_LOG = '/var/log/mp716-factory-recovery.log';

function audit(line) {
	let log = open(AUDIT_LOG, 'a');
	if (!log) return;
	log.write(sprintf('%u %s\n', time(), line));
	log.close();
}

export function factory_recovery_visible() {
	return factory_recovery_enabled() || upgrade_policy() != 'production';
};

export function factory_recovery_info() {
	let visible = factory_recovery_visible();
	let flash = factory_recovery_enabled() && firmware_flash_allowed();
	return {
		visible: visible,
		flashAllowed: flash,
		currentVersion: firmware_version(),
		targetVersion: '0.14.0',
		targetLabel: '原厂 WEB014',
		imageType: 'factory-recovery',
		partitionBytes: 8060928,
		preserveCloudLedger: true,
		keepUserConfig: false,
		uploadHint: '先 POST system/firmware-package/verify?async=1&keep=0&factory_recovery=1 上传签名恢复包，再 POST system/factory-recovery/apply',
		risk: '仅写入 firmware 分区；不保留自研系统配置；失败可能需串口救砖',
		status: visible ? (flash ? 'READY' : 'VALIDATION_ONLY') : 'HIDDEN',
	};
};

export function route_factory_recovery(bus, method, path, body, owner) {
	if (!match(path, /^system\/factory-recovery\//)) return null;
	if (!factory_recovery_visible()) return { error: 'NOT_IMPLEMENTED', message: '未授权' };
	if (!match(owner || '', /^[a-f0-9]{32}$/)) return { error: 'VALIDATION', message: '无效会话' };
	if (method == 'GET' && path == 'system/factory-recovery/info')
		return { data: factory_recovery_info() };
	if (method != 'POST') return { error: 'VALIDATION', message: '无效请求方式' };
	if (firmware_job_busy())
		return { error: 'DEVICE_BUSY', message: '升级任务进行中' };
	if (path == 'system/factory-recovery/apply') {
		let job_id = trim(body?.job_id || body?.taskId || '');
		if (!match(job_id, /^[0-9a-f]{16}$/))
			return { error: 'VALIDATION', message: '缺少有效 job_id' };
		let result = apply_firmware_job(job_id, false,
			{ factory_recovery: true, confirmToken: body?.confirmToken });
		if (result?.error)
			return { error: result.error.code || 'VALIDATION', message: result.error.message };
		audit(sprintf('submitted owner=%s job=%s', owner, job_id));
		return { data: result.data };
	}
	if (path == 'system/factory-recovery/verify')
		return { error: 'VALIDATION', message: '请使用 system/firmware-v2/upload?async=1&factory_recovery=1' };
	return { error: 'VALIDATION', message: '未知操作' };
};
