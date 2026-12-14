'use strict';
import { popen, unlink, stat, writefile } from 'fs';
import {
	firmware_capacity_check, job_clear_apply_result, job_get, job_can_apply, job_mark_phase,
	reverify_job_image, with_job_lock
} from '/usr/share/mp716/firmware-job.uc';
import { factory_recovery_enabled, firmware_flash_allowed, flash_gate_confirmed, upgrade_policy } from '/usr/share/mp716/upgrade-policy.uc';

export const APPLY_STAGING_PATH = '/tmp/mp716-firmware-upload-apply.mp716upd';

function shellquote(v) {
	return "'" + replace(v, "'", "'\\''") + "'";
}

function apply_firmware_package(path, keep, verify_report, extras, factory_recovery) {
	if (!firmware_flash_allowed())
		return { ok: false, status: 403, code: 'FORBIDDEN', message: '固件刷写未开启（生产需 gate+platform；开发需实验室开关）' };
	if (!stat('/usr/sbin/mp716-sysupgrade'))
		return { ok: false, status: 404, code: 'NOT_IMPLEMENTED', message: '未安装 OpenWrt sysupgrade 适配器' };
	let cmd = '/usr/sbin/mp716-sysupgrade apply ' + shellquote(path);
	if (type(extras?.uploaded_at) == 'int' && extras.uploaded_at > 0)
		cmd = 'MP716_UPLOAD_COMPLETED_AT=' + shellquote(sprintf('%d', extras.uploaded_at)) +
			' MP716_UPLOAD_JOB_ID=' + shellquote(extras.job_id) + ' ' + cmd;
	if (keep)
		cmd += ' --keep-config';
	if (factory_recovery)
		cmd = 'MP716_FACTORY_RECOVERY=1 ' + cmd;
	if (upgrade_policy() == 'laboratory' && stat('/etc/mp716/allow-flash-upgrade') && !flash_gate_confirmed()) {
		let gate = '/tmp/mp716-lab-flash-gate', plat = '/tmp/mp716-lab-platform';
		writefile(gate, 'serial-recovery-verified\n');
		writefile(plat, 'confirmed\n');
		cmd = 'MP716_GATE_FILE=' + shellquote(gate) + ' MP716_PLATFORM_FILE=' + shellquote(plat) + ' ' + cmd;
	}
	let child = popen('/bin/sh -c ' + shellquote(cmd + ' 2>&1'), 'r');
	if (!child)
		return { ok: false, status: 500, code: 'INTERNAL', message: '无法启动固件刷写' };
	let output = child.read('all') || '';
	let status = child.close();
	let async_submit = false;
	try {
		let row = json(trim(output));
		async_submit = row?.detail == 'submitted';
	} catch (e) {}
	if (status == 0) {
		let data = {
			ok: true, code: 0, signature_checked: true, flash_write: true, upgraded: false,
			detail: async_submit ? 'submitted' : 'ok',
			message: factory_recovery ? '原厂恢复已提交，设备将重启' : '固件刷写已提交，设备将重启',
			factory_recovery,
		};
		if (type(verify_report) == 'object' && verify_report)
			for (let k, v in verify_report)
				if (k != 'flash_write' && k != 'ok' && k != 'upgraded')
					data[k] = v;
		if (type(extras) == 'object' && extras)
			for (let k, v in extras)
				data[k] = v;
		return { ok: true, data: data, async_submit: async_submit };
	}
	if (stat(path) && !async_submit)
		unlink(path);
	let report;
	try { report = json(output); } catch (e) { report = null; }
	if (report)
		return { ok: false, status: 400, code: 'VALIDATION', message: report.detail || report.error || '固件刷写失败', details: report };
	return { ok: false, status: 400, code: 'VALIDATION', message: trim(output) || '固件刷写失败', details: { output: substr(output, 0, 4096) } };
};

export function factory_recovery_apply_error(recovery_job, options, enabled) {
	let requested = options?.factory_recovery === true;
	if (requested !== recovery_job)
		return { code: 'VALIDATION', message: recovery_job
			? '原厂恢复任务必须通过专用入口提交'
			: '任务不是原厂恢复任务，请重新上传 014 原厂包或签名恢复包' };
	if (!recovery_job) return null;
	if (!enabled)
		return { code: 'FORBIDDEN', message: '原厂恢复开关未开启' };
	if (options.confirmToken !== 'RESTORE_STOCK_014')
		return { code: 'VALIDATION', message: '需要二次确认恢复原厂 014' };
	return null;
};

export function apply_firmware_job(job_id, keep, options) {
	return with_job_lock(() => {
		if (!firmware_flash_allowed())
			return { error: { code: 'FORBIDDEN', message: '固件刷写未开放，请核对恢复验收和设备发布公钥' } };
		let job = job_get(job_id);
		if (!job_can_apply(job))
			return { error: { code: 'VALIDATION', message: '升级任务已过期、被替换或已提交' } };
		let recovery = job.factory_recovery === true;
		let authorization = factory_recovery_apply_error(recovery, options, recovery && factory_recovery_enabled());
		if (authorization) return { error: authorization };
		let rev = reverify_job_image(job);
		if (rev.error)
			return { error: { code: 'VALIDATION', message: rev.error, details: rev.report } };
		if (recovery) {
			let kind = rev.report?.image_type;
			if (kind != 'factory-recovery' && kind != 'stock-014-bin')
				return { error: { code: 'VALIDATION', message: '原厂恢复包类型无效' } };
			if (rev.report.firmware_version !== '0.14.0')
				return { error: { code: 'VALIDATION', message: '原厂恢复目标版本不是 0.14.0' } };
		} else if (rev.report?.image_type === 'factory-recovery' || rev.report?.image_type === 'stock-014-bin')
			return { error: { code: 'VALIDATION', message: '原厂恢复包请使用专用入口' } };
		let apply_keep = !recovery && keep;
		let cap = firmware_capacity_check(job.size, rev.report.unified_bin === true ? 'apply_in_place' : 'apply');
		if (!cap.ok)
			return { error: { code: cap.code || 'VALIDATION', message: cap.message || '容量不足', details: cap } };
		job_clear_apply_result();
		job_mark_phase(job_id, 'submitted', { keep: apply_keep == true, factory_recovery: !!job.factory_recovery });
		let result = apply_firmware_package(job.path, apply_keep, rev.report,
			{ job_id: job_id, taskId: job_id, uploaded_at: job.created_at }, recovery);
		if (!result.ok) {
			job_mark_phase(job_id, stat(job.path) ? 'verified' : 'failed', { keep: apply_keep == true });
			return { error: { code: result.code || 'VALIDATION', message: result.message, details: result.details }, http_status: result.status };
		}
		job_mark_phase(job_id, 'applying', { path: APPLY_STAGING_PATH });
		return { data: result.data };
	});
};
