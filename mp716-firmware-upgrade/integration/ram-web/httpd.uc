#!/usr/bin/env ucode
'use strict';

import { connect } from 'ubus';
import { popen, stdin, writefile, unlink, chmod, stat, readfile, mkdir } from 'fs';
import { cursor } from 'uci';
import { acquire, release } from '/usr/share/mp716/admin-state.uc';
import { root_password_unset, setup_lan_client, setup_password_valid, web_login_account, web_login_password_set } from '/usr/share/mp716/auth-bootstrap.uc';
import { firmware_version, firmware_upload_date } from '/usr/share/mp716/build-meta.uc';
import { FIRMWARE_MAX_BYTES, stream_firmware_upload, job_status_payload, reverify_job_image, job_get, job_mark_phase, firmware_capacity_check, job_clear_apply_result, with_job_lock, job_can_apply, firmware_boot_result, firmware_service_status } from '/usr/share/mp716/firmware-job.uc';
import { firmware_verifier_present, firmware_flash_allowed, firmware_policy_payload, flash_gate_confirmed, upgrade_policy } from '/usr/share/mp716/upgrade-policy.uc';
import { route_native } from '/usr/share/mp716/dispatch.uc';
import { system_action_status } from '/usr/share/mp716/system-admin.uc';
import { capabilities } from '/usr/share/mp716/capabilities.uc';
import { perf_enabled, perf_begin, perf_monotonic_ms, perf_shell_ms, perf_log, perf_set_ubus_connect_ms, perf_set_session_access_ms } from '/usr/share/mp716/perf-diag.uc';

function reply(status, body) {
	printf('Status: %d %s\r\nContent-Type: application/json; charset=utf-8\r\nCache-Control: no-store\r\n\r\n%J\n',
		status, status == 200 ? 'OK' : 'Error', body);
}

function ok(data) {
	reply(200, { ok: true, data: data, ts: time() });
}

function localize_verify_message(message, details) {
	let raw = trim(message || '');
	let detail = '';
	if (type(details) == 'object' && details)
		detail = trim(details.detail || details.error || '');
	let text = length(raw) ? raw : detail;
	let lower = lc(text);
	if (index(lower, 'signing key id does not match') >= 0 || index(lower, 'signing key does not match') >= 0)
		return '固件包签名密钥与本机公钥不一致，请使用与本机匹配的同批正式签名包';
	if (index(lower, 'ed25519 signature rejected') >= 0)
		return '固件包签名校验失败，文件可能损坏或被篡改';
	if (index(lower, 'magic is not mp716upd') >= 0)
		return '固件包格式不正确，请上传 MP716 签名固件包';
	if (index(lower, 'not newer than the installed') >= 0)
		return '签名有效，但包版本不高于当前版本，未执行升级';
	if (index(lower, 'not enough free memory') >= 0 || index(lower, 'low_memory') >= 0)
		return '系统可用内存不足，无法完成固件校验';
	if (index(lower, 'image product does not match') >= 0)
		return '固件包产品型号与本机不符';
	if (index(lower, 'hardware revision') >= 0)
		return '固件包硬件修订与本机档案不符';
	if (index(lower, 'base firmware') >= 0)
		return '固件包基线版本与本机不符';
	if (index(lower, 'shorter than') >= 0 || index(lower, 'truncated') >= 0)
		return '固件包不完整或已截断，请重新下载完整的签名固件包';
	if (index(lower, 'hash does not match') >= 0)
		return '固件包内容校验和不一致，请重新下载后再试';
	if (index(lower, 'does not match') >= 0 || index(lower, 'invalid') >= 0 ||
	    index(lower, 'rejected') >= 0 || index(lower, 'truncated') >= 0 ||
	    index(lower, 'manifest') >= 0 || index(lower, 'signature') >= 0 ||
	    index(lower, 'format') >= 0 || index(lower, 'uimage') >= 0 ||
	    index(lower, 'squashfs') >= 0)
		return '固件校验未通过，请使用与本机匹配的正式签名固件包';
	return length(text) ? text : '固件校验失败';
}

function fail(status, code, message, details) {
	/* 失败时同时返回 details 与 data，避免调试面板只看 data 时以为“没有数据” */
	let body = { ok: false, code: code, message: message, ts: time() };
	if (details != null) {
		body.details = details;
		body.data = details;
	}
	reply(status, body);
}

function setup_visible(ubus) {
	return ubus && web_login_account(cursor()) == 'root' && root_password_unset(readfile('/etc/shadow')) &&
		setup_lan_client(ubus.call('network.interface.lan', 'status', {}),
			getenv('SERVER_ADDR'), getenv('REMOTE_ADDR'));
}

function setup_password(ubus, password) {
	let host = getenv('SERVER_ADDR'), origin = getenv('HTTP_ORIGIN') || '';
	if (!setup_visible(ubus) || (origin != 'http://' + host && origin != 'https://' + host))
		return fail(403, 'FORBIDDEN', '请在有线管理地址完成首次设置');
	if (!setup_password_valid(password))
		return fail(400, 'VALIDATION', '管理员密码必须为 8–32 位且不能含控制字符');
	if (!acquire())
		return fail(409, 'BUSY', '首次设置正在进行，请稍后重试');
	let result = 'failed';
	try {
		if (!root_password_unset(readfile('/etc/shadow'))) {
			result = 'already-set';
		} else {
			let process = popen('/bin/busybox passwd root >/dev/null 2>&1', 'w');
			if (process) {
				process.write(password + '\n' + password + '\n');
				if (process.close() == 0) result = 'saved';
			}
		}
	} catch (e) {
		result = 'failed';
	}
	release();
	if (result == 'already-set')
		return fail(409, 'BUSY', '管理员密码已设置，请刷新后登录');
	if (result != 'saved')
		return fail(500, 'INTERNAL', '无法保存管理员密码');
	return true;
}

function login(ubus) {
	let content_length = int(getenv('CONTENT_LENGTH') || '0');
	if (content_length <= 0 || content_length > 4096)
		return fail(400, 'VALIDATION', '登录请求无效');
	let credentials;
	try {
		credentials = json(stdin.read(content_length));
	} catch (e) {
		return fail(400, 'VALIDATION', '登录请求无效');
	}
	let name = credentials?.username;
	let password = credentials?.password;
	if ((name != 'admin' && name != 'root') || type(password) != 'string' || !length(password))
		return fail(401, 'UNAUTHORIZED', '用户名或密码错误');
	if (credentials?.initializePassword === true && setup_password(ubus, password) !== true)
		return;
	if (!web_login_password_set(cursor(), readfile('/etc/shadow')))
		return fail(400, 'VALIDATION', '管理员密码尚未设置，请在有线管理地址完成首次设置');
	let session = ubus.call('session', 'login', {
		scope: 'access',
		username: web_login_account(cursor()),
		password: password,
		timeout: 600,
	});
	if (!session?.ubus_rpc_session)
		return fail(401, 'UNAUTHORIZED', '用户名或密码错误');
	ubus.call('session', 'set', {
		ubus_rpc_session: session.ubus_rpc_session,
		values: { username: name, token: session.ubus_rpc_session },
		acls: ['mp716-admin'],
	});
	return ok({ token: session.ubus_rpc_session, expiresIn: session.timeout || 600 });
}

const FIRMWARE_VERIFY_MAX_BYTES = FIRMWARE_MAX_BYTES;

function shellquote(v) {
	return "'" + replace(v, "'", "'\\''") + "'";
}

function trim_file(path) {
	let raw = readfile(path);
	return raw ? trim(raw) : '';
}

function firmware_info_payload() {
	let upload = firmware_verifier_present();
	let pol = firmware_policy_payload();
	let payload = {
		currentVersion: firmware_version(), buildDate: firmware_upload_date(), hardware: 'MP716',
		canUpgrade: upload, flashUpgradeEnabled: pol.flashUpgradeEnabled,
		validationOnly: pol.validationOnly,
		hardwareValidated: pol.hardwareValidated,
		recoveryVerified: pol.recoveryVerified,
		recoveryWaived: pol.recoveryWaived,
		maxBytes: FIRMWARE_VERIFY_MAX_BYTES, maxSizeLabel: '8M',
		upgradeEngine: 'v2',
	};
	if (pol.upgradePolicy != 'production')
		payload.upgradePolicy = pol.upgradePolicy;
	return payload;
}

function firmware_v2_info_payload() {
	let policy = firmware_policy_payload();
	return {
		engine: 'v2',
		model: 'yunxm,mp716',
		flashReal: policy.flashUpgradeEnabled,
		dryRunOnly: !policy.flashUpgradeEnabled,
		upgradePolicy: policy.upgradePolicy,
		recoveryVerified: policy.recoveryVerified,
		recoveryWaived: policy.recoveryWaived,
		maxBytes: FIRMWARE_VERIFY_MAX_BYTES,
		partitionBytes: FIRMWARE_MAX_BYTES,
	};
}

function parse_verify_output(raw, status) {
	let report;
	try {
		report = json(raw || '');
	} catch (e) {
		return { error: fail(500, 'INTERNAL', '固件校验器返回无效结果') };
	}
	if (status != 0 || report?.ok != true || report?.signature_checked != true || report?.flash_write != false)
		return { error: fail(400, 'VALIDATION', report?.detail || report?.error || '固件校验失败', report) };
	return { data: report };
}

function verify_firmware_report(path) {
	let child = popen('/usr/sbin/mp716-upgraded check --image ' + path, 'r');
	if (child) {
		let raw = child.read('all');
		let status = child.close();
		try {
			json(raw || '');
			return parse_verify_output(raw, status);
		} catch (e) { /* fall through to legacy verifier */ }
	}
	child = popen('sh -c "/usr/sbin/mp716-package-verify < ' + path + '"', 'r');
	if (!child)
		return { error: fail(500, 'INTERNAL', '无法启动固件校验器') };
	return parse_verify_output(child.read('all'), child.close());
}

function query_value(name) {
	for (let part in split(getenv('QUERY_STRING') || '', '&')) {
		let kv = split(part, '=');
		if (kv[0] == name) return kv[1] || '';
	}
	return null;
}

function firmware_upload_mode() {
	// uhttpd does not forward custom X- headers to CGI. The query string does arrive.
	let mode = lc(trim(query_value('mode') || getenv('HTTP_X_MP716_UPGRADE_MODE') || getenv('HTTP_X_MP716_FLASH') || 'verify'));
	if (index(['1', 'true', 'flash', 'apply'], mode) >= 0)
		return 'flash';
	return 'verify';
}

function firmware_keep_settings() {
	let q = query_value('keep');
	let v = lc(trim(q != null ? q : (getenv('HTTP_X_MP716_KEEP_SETTINGS') || '1')));
	return index(['0', 'false', 'no'], v) < 0;
}

const APPLY_STAGING_PATH = '/tmp/mp716-firmware-upload-apply.mp716upd';

function apply_firmware_package(path, keep, verify_report, extras) {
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
			detail: async_submit ? 'submitted' : 'ok', message: '固件刷写已提交，设备将重启',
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
}

function apply_locked_job(job_id, keep) {
	if (!firmware_flash_allowed())
		return fail(403, 'FORBIDDEN', '固件刷写未开放，请核对恢复验收和设备发布公钥');
	let job = job_get(job_id);
	if (!job_can_apply(job))
		return fail(400, 'VALIDATION', '升级任务已过期、被替换或已提交');
	let rev = reverify_job_image(job);
	if (rev.error)
		return fail(400, 'VALIDATION', rev.error, rev.report);
	let cap = firmware_capacity_check(job.size, rev.report.unified_bin === true ? 'apply_in_place' : 'apply');
	if (!cap.ok) {
		let st = cap.code == 'LOW_TMP' ? 507 : cap.code == 'LOW_MEMORY' ? 507 : 400;
		return fail(st, cap.code || 'VALIDATION', cap.message || '容量不足', cap);
	}
	job_clear_apply_result();
	job_mark_phase(job_id, 'submitted', { keep: keep == true });
	let result = apply_firmware_package(job.path, keep, rev.report, { job_id, taskId: job_id, uploaded_at: job.created_at });
	if (!result.ok) {
		job_mark_phase(job_id, stat(job.path) ? 'verified' : 'failed', { keep: keep == true });
		return fail(result.status || 400, result.code || 'VALIDATION', result.message || '固件刷写失败', result.details);
	}
	job_mark_phase(job_id, 'applying', { path: APPLY_STAGING_PATH });
	return ok(result.data);
}

function apply_job_by_id(job_id, keep) {
	let result = with_job_lock(() => apply_locked_job(job_id, keep));
	if (result?.error)
		return fail(result.error.code == 'DEVICE_BUSY' ? 409 : 500, result.error.code, result.error.message);
	return result;
}

function upload_firmware_package(allow_inline_flash) {
	if (!firmware_verifier_present())
		return fail(404, 'NOT_IMPLEMENTED', '设备未安装固件校验器');
	let job_id = trim(query_value('job_id') || '');
	let mode = firmware_upload_mode();
	if (mode == 'flash' && (!allow_inline_flash || upgrade_policy() == 'production'))
		return fail(403, 'FORBIDDEN', '请先上传并校验固件，再提交已校验的升级任务');
	if (mode == 'flash' && length(job_id)) {
		return apply_job_by_id(job_id, firmware_keep_settings());
	}
	let size = int(getenv('CONTENT_LENGTH') || '0');
	if (size <= 0)
		return fail(400, 'VALIDATION', '请选择固件文件');
	if (size > FIRMWARE_VERIFY_MAX_BYTES)
		return fail(400, 'VALIDATION', '固件文件不能超过 8M');
	let async_verify = mode == 'verify' && query_value('async') == '1';
	if (async_verify && !stat('/usr/sbin/mp716-upgraded'))
		return fail(503, 'NOT_IMPLEMENTED', '设备缺少异步验签所需的固件校验器');
	let uploaded = stream_firmware_upload(size, async_verify);
	if (uploaded.error) {
		let e = uploaded.error;
		if (type(e) != 'object' || !e)
			e = { code: 'VALIDATION', message: sprintf('%s', e), details: null };
		let code = e.code || 'VALIDATION';
		let status = code == 'LOW_MEMORY' || code == 'LOW_TMP' ? 507 : code == 'DEVICE_BUSY' ? 409 : code == 'INTERNAL' ? 500 : 400;
		let report = e.details != null ? e.details : e;
		if (type(report) != 'object')
			report = { ok: false, detail: sprintf('%s', e.message || e) };
		return fail(status, code, localize_verify_message(e.message || e.error, report), report);
	}
	let job = uploaded.job;
	if (async_verify)
		return ok({ job_id: job.job_id, taskId: job.job_id, state: 'QUEUED', flash_write: false });
	let report = uploaded.report;
	let data = report;
	data.job_id = job.job_id;
	data.taskId = job.job_id;
	data.flash_write = false;
	if (mode == 'flash') {
		return apply_job_by_id(job.job_id, firmware_keep_settings());
	}
	return ok(data);
}

function firmware_v2_upload() {
	return upload_firmware_package(false);
}

function firmware_v2_status() {
	let id = trim(query_value('job_id') || query_value('taskId') || '');
	return ok(job_status_payload(id));
}

function firmware_v2_apply(body) {
	let job_id = trim(body?.job_id || body?.taskId || '');
	if (!length(job_id))
		return fail(400, 'VALIDATION', '缺少 job_id');
	let keep = body?.keepSettings != false;
	return apply_job_by_id(job_id, keep);
}

const SESSION_CACHE_DIR = '/tmp/mp716-api-cache';
const SESSION_CACHE_MS = 250;

function session_cache_path(token) {
	return SESSION_CACHE_DIR + '/sess_' + token + '.json';
}

function session_access_cached(token) {
	if (!match(token, /^[0-9a-f]{32}$/)) return null;
	let path = session_cache_path(token);
	if (!stat(path)) return null;
	try {
		let row = json(readfile(path) || '{}');
		if (type(row.at) != 'int' || type(row.ok) != 'bool') return null;
		if (perf_monotonic_ms() - row.at > SESSION_CACHE_MS) return null;
		return row.ok;
	} catch (e) { return null; }
}

function session_access_store(token, ok) {
	if (!stat(SESSION_CACHE_DIR)) mkdir(SESSION_CACHE_DIR, 0755);
	writefile(session_cache_path(token), sprintf('%J', { at: perf_monotonic_ms(), ok: ok == true }));
}

function session_access_invalidate(token) {
	let path = session_cache_path(token);
	if (stat(path)) unlink(path);
}

function session_access(ubus, token, method) {
	let cached = method == 'GET' ? session_access_cached(token) : null;
	if (cached != null) return cached;
	let t_session = perf_enabled() ? perf_monotonic_ms() : 0;
	let session = ubus.call('session', 'access', {
		ubus_rpc_session: token, scope: 'ubus', object: 'mp716', function: '*',
	});
	if (t_session) perf_set_session_access_ms(perf_monotonic_ms() - t_session);
	let granted = session?.access == true;
	if (method == 'GET') session_access_store(token, granted);
	else session_access_invalidate(token);
	return granted;
}

function main() {
	let path = split(getenv('REQUEST_URI') || '', '?')[0];
	let method = getenv('REQUEST_METHOD');
	if (index(path,'/cgi-bin/mp716/')!=0) return fail(404,'NOT_IMPLEMENTED','未知接口');
	if (method == 'GET' && path == '/cgi-bin/mp716/auth/prelogin') {
		let c = cursor();
		let ubus = connect();
		let firstBoot = c.get('system', '@system[0]', 'mp716_wizard_complete') == '0' ? 1 : 0;
		let setupRequired = root_password_unset(readfile('/etc/shadow')) && !!(ubus && setup_visible(ubus));
		let stockPending = stat('/etc/mp716-migration/stock-014') || stat('/etc/mp716-migration/migration.json');
		let stockMigrationFailed = stat('/etc/uci-defaults/98-mp716-014-migration') && !stockPending;
		let loginAccount = web_login_account(c);
		let loginCredentialHint = setupRequired
			? '请通过有线 LAN 地址完成首次管理员密码设置'
			: stockPending
				? '原厂配置正在迁移，请等待设备自动重启完成后再登录'
				: stockMigrationFailed
					? '原厂配置迁移未完成，请查看系统日志或恢复出厂后重试'
					: loginAccount == 'admin'
						? '网页请使用原厂网页管理员密码（通常为初始化时设置的 admin，与 SSH root 密码不同）'
						: '请使用 SSH root 密码登录（与原厂网页 admin 密码可能不同）';
		return ok({
			firstBoot: firstBoot, needAuthorized: 1, setupRequired: setupRequired,
			stockMigrationPending: stockPending ? 1 : 0,
			stockMigrationFailed: stockMigrationFailed ? 1 : 0,
			loginCredentialHint: loginCredentialHint,
			bootId: trim(readfile('/proc/sys/kernel/random/boot_id') || ''),
			firmwareVersion: firmware_version(), firmwareBoot: firmware_boot_result(),
			...(query_value('upgrade') == '1' ? { firmwareServices: firmware_service_status(c) } : {}),
			...system_action_status(),
		});
	}
	let t_ubus = perf_enabled() ? perf_monotonic_ms() : 0;
	let ubus = connect();
	if (t_ubus) perf_set_ubus_connect_ms(perf_monotonic_ms() - t_ubus);
	if (!ubus)
		return fail(503, 'INTERNAL', '设备会话服务不可用');
	if (method == 'POST' && path == '/cgi-bin/mp716/auth/login')
		return login(ubus);
	let header = getenv('HTTP_AUTHORIZATION') || '';
	let token = substr(header, 0, 7) == 'Bearer ' ? substr(header, 7) : '';
	if (!match(token, /^[0-9a-f]{32}$/) || token == '00000000000000000000000000000000')
		return fail(401, 'UNAUTHORIZED', '会话无效或已过期');
	if (!session_access(ubus, token, method))
		return fail(401, 'UNAUTHORIZED', '会话无效或已过期');
	if (method == 'GET' && path == '/cgi-bin/mp716/home/dashboard')
		writefile('/tmp/mp716-ui-active', '');
	if (method == 'POST')
		session_access_invalidate(token);
	if (method == 'POST' && path == '/cgi-bin/mp716/auth/logout') {
		ubus.call('session', 'destroy', { ubus_rpc_session: token });
		return ok(null);
	}
	if (method == 'GET' && path == '/cgi-bin/mp716/system/ping')
		return ok({ latencyMs: 0 });
	if (method == 'GET' && path == '/cgi-bin/mp716/system/capabilities')
		return ok(capabilities());
	if (method == 'GET' && path == '/cgi-bin/mp716/network/status') {
		let c = cursor();
		let policy = firmware_policy_payload();
		let interfaces = {};
		for (let name in ['lan', 'wan']) {
			let status = ubus.call('network.interface.' + name, 'status', {});
			interfaces[name] = {
				available: status != null, up: status?.up == true,
				protocol: status?.proto || c.get('network', name, 'proto'),
				device: status?.l3_device || status?.device || '',
				addresses: status?.['ipv4-address'] || [],
				dns: status?.['dns-server'] || [],
				mtu: int(c.get('network', name, 'mtu') || '1500'),
			};
		}
		return ok({ interfaces: interfaces,
			upnpEnabled: c.get('upnpd', 'config', 'enabled') == '1',
			hardwareValidated: policy.hardwareValidated,
			flashUpgradeEnabled: policy.flashUpgradeEnabled,
			firmwareVerifyEnabled: firmware_verifier_present() });
	}
	if (method == 'GET' && path == '/cgi-bin/mp716/system/firmware') {
		try {
			return ok(firmware_info_payload());
		} catch (e) {
			return fail(500, 'INTERNAL', '无法读取固件信息', { reason: e.message || sprintf('%s', e) });
		}
	}
	if (method == 'GET' && path == '/cgi-bin/mp716/system/firmware-v2/info')
		return ok(firmware_v2_info_payload());
	if (method == 'GET' && path == '/cgi-bin/mp716/system/firmware-v2/status')
		return firmware_v2_status();
	if (method == 'POST' && path == '/cgi-bin/mp716/system/firmware-package/verify')
		return upload_firmware_package(true);
	if (method == 'POST' && path == '/cgi-bin/mp716/system/firmware-v2/upload')
		return firmware_v2_upload();
	if (method == 'POST' && path == '/cgi-bin/mp716/system/upgrade')
		return upload_firmware_package(true);
	let body = {};
	if (method == 'POST') {
		let size = int(getenv('CONTENT_LENGTH') || '0');
		let limit = path == '/cgi-bin/mp716/system/restore' ? 2097152 :
			path == '/cgi-bin/mp716/vpn/openvpn/upload' ? 360448 : 65536;
		if (size < 0 || size > limit) return fail(400, 'VALIDATION', '请求内容过大');
		try { body = size ? json(stdin.read(size)) : {}; }
		catch (e) { return fail(400, 'VALIDATION', '无效的 JSON 请求'); }
		if (type(body) != 'object') return fail(400, 'VALIDATION', '无效的请求对象');
	}
	let api_path = substr(path, length('/cgi-bin/mp716/'));
	if (method == 'GET' && api_path == 'system/logs')
		body.limit = query_value('limit');
	if (method == 'POST' && api_path == 'system/firmware-v2/apply')
		return firmware_v2_apply(body);
	let t0 = perf_enabled() ? perf_monotonic_ms() : 0;
	if (perf_enabled()) perf_begin(substr(token, 0, 8), api_path);
	try {
		let result = route_native(ubus, method, api_path, body, token);
		if (result?.error) {
			let status = { DEVICE_BUSY: 409, NOT_IMPLEMENTED: 404, INTERNAL: 500, TIMEOUT: 504 };
			return fail(status[result.error] || 400, result.error, result.message);
		}
		if (result != null) {
			if (t0) {
				let ser0 = perf_monotonic_ms();
				let response = ok(result.data);
				perf_log(api_path, perf_monotonic_ms() - t0, perf_monotonic_ms() - ser0);
				return response;
			}
			return ok(result.data);
		}
	} catch (e) { return fail(500, 'INTERNAL', '设备接口执行失败', { reason: e.message || sprintf('%s', e) }); }
	return fail(404, 'NOT_IMPLEMENTED', '此接口在测试固件中不可用');
}

main();
