'use strict';
/**
 * 上传、验签和 apply 共用一个 /tmp 镜像。验签任务由管理服务启动。
 */
import { popen, stdin, writefile, unlink, chmod, stat, readfile, mkdir, open, rename, glob } from 'fs';
import { persist_web_upload_catalog } from '/usr/share/mp716/build-meta.uc';

export const FIRMWARE_MAX_BYTES = 8060928;
export const STREAM_CHUNK = 65536;
const JOB_ROOT = '/tmp/mp716-upgrade';
const JOB_DIR = JOB_ROOT + '/jobs';
const JOB_LOCK = JOB_ROOT + '/jobs.lock';
const ACTIVE_JOB = JOB_ROOT + '/active-job.json';
const APPLY_RESULT = JOB_ROOT + '/apply-result.json';
const MEM_VERIFY_EXTRA_KB = 2 * 1024;
const TMP_MIN_EXTRA_KB = 512;
const VERIFIED_TTL = 30 * 60;
const VERIFY_TIMEOUT = 90;
const VERIFY_DEADLINE = VERIFY_TIMEOUT + 30;

function shellquote(v) {
	return "'" + replace(v, "'", "'\\''") + "'";
}

function upper_state(name) {
	name = lc(trim(name || ''));
	if (name == 'uploading') return 'UPLOADING';
	if (name == 'queued') return 'QUEUED';
	if (name == 'verifying') return 'VERIFYING';
	if (name == 'verified') return 'VERIFIED';
	if (name == 'submitted') return 'SUBMITTED';
	if (name == 'applying') return 'APPLYING';
	if (name == 'rebooting') return 'REBOOTING';
	if (name == 'boot_confirmed') return 'BOOT_CONFIRMED';
	if (name == 'failed') return 'FAILED';
	return 'UNKNOWN';
}

export function job_public_phase(phase, device_state) {
	/* 设备 state 记录的是上一次刷写；正在刷写/已提交的任务以其自身 phase 为准，避免旧 SUCCESS 误报 BOOT_CONFIRMED */
	if (index(['submitted', 'applying'], phase || '') >= 0)
		return upper_state(phase);
	if (index(['', 'rebooting'], phase || '') < 0)
		return upper_state(phase);
	if (device_state == 'SUCCESS') return 'BOOT_CONFIRMED';
	if (device_state == 'FAILED') return 'FAILED';
	if (index(['REBOOT_REQUIRED', 'BOOT_VERIFYING'], device_state) >= 0) return 'REBOOTING';
	return upper_state(phase);
};

function device_failure_message() {
	let raw = readfile('/etc/mp716-upgrade/state') || '';
	let error = '', expected = '';
	for (let line in split(raw, '\n')) {
		let m = match(line, /^error=(.*)$/);
		if (m) error = m[1];
		m = match(line, /^expected_custom_firmware=(.*)$/);
		if (m) expected = m[1];
	}
	if (error == 'version')
		return '上次升级未生效：新镜像启动后的版本与升级包不符' +
			(length(expected) ? '（升级包 ' + expected + '）' : '') + '，设备继续运行当前版本';
	return '上次升级未生效' + (length(error) ? '（' + error + '）' : '') + '，设备继续运行当前版本';
}

export function firmware_boot_result() {
	let raw = readfile('/etc/mp716-upgrade/state') || '';
	let result = {};
	for (let line in split(raw, '\n')) {
		let m = match(line, /^(state|expected_custom_firmware)=(.*)$/);
		if (m) result[m[1]] = m[2];
	}
	return { state: result.state || '', expectedVersion: result.expected_custom_firmware || '' };
};

function lan_ipv4_tcp_listening(lan, listeners, port_re) {
	if (!lan?.up) return false;
	let addresses = {};
	for (let entry in lan['ipv4-address'] || []) {
		let octets = match(entry.address || '', /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/);
		if (!octets || int(octets[1]) > 255 || int(octets[2]) > 255 ||
		    int(octets[3]) > 255 || int(octets[4]) > 255 || entry.address == '0.0.0.0') continue;
		// The MP716 kernel prints IPv4 addresses in little-endian order in /proc/net/tcp.
		addresses[sprintf('%02X%02X%02X%02X', int(octets[4]), int(octets[3]), int(octets[2]), int(octets[1]))] = true;
	}
	if (!length(keys(addresses))) return false;
	addresses['00000000'] = true;
	for (let line in split(listeners || '', '\n')) {
		let row = match(line, port_re);
		if (row && addresses[uc(row[1])]) return true;
	}
	return false;
}

export function ssh_lan_ipv4_listening(lan, listeners) {
	return lan_ipv4_tcp_listening(lan, listeners,
		/^[ \t]*[0-9]+:[ \t]+([0-9A-Fa-f]{8}):0016[ \t]+[0-9A-Fa-f]+:[0-9A-Fa-f]+[ \t]+0A[ \t]/);
};

export function http_lan_ipv4_listening(lan, listeners) {
	return lan_ipv4_tcp_listening(lan, listeners,
		/^[ \t]*[0-9]+:[ \t]+([0-9A-Fa-f]{8}):0050[ \t]+[0-9A-Fa-f]+:[0-9A-Fa-f]+[ \t]+0A[ \t]/);
};

export function firmware_service_status(config, lan) {
	let wifi_disabled = config.get('wireless', 'radio0', 'disabled') == '1' ||
		config.get('wireless', 'default_radio0', 'disabled') == '1';
	let wifi_up = trim(readfile('/sys/class/net/phy0-ap0/carrier', 8) || '') == '1';
	let ssh_listening = ssh_lan_ipv4_listening(lan, readfile('/proc/net/tcp', 65536));
	let agent_enabled = config.get('mp716_cloud', 'main', 'enabled') == '1';
	let agent_reported = false;
	let response_path = '/tmp/mp716-cloud/response.json';
	let response_stat = agent_enabled ? stat(response_path) : null;
	if (response_stat) {
		try {
			let response = json(readfile(response_path, 65536) || '{}');
			let age = time() - response_stat.mtime;
			let interval = type(response?.nexttime) == 'int' ? response.nexttime : 0;
			agent_reported = response?.status === 0 && age >= 0 && age <= max(30, 3 * interval);
		} catch (e) { }
	}
	return {
		wifi: wifi_disabled ? 'disabled' : (wifi_up ? 'ready' : 'waiting'),
		ssh: ssh_listening ? 'ready' : 'waiting',
		agent: !agent_enabled ? 'disabled' : (agent_reported ? 'ready' : 'waiting'),
	};
};

function mem_available_kb() {
	let field = match(readfile('/proc/meminfo') || '', /(^|\n)MemAvailable:[ \t]+([0-9]+)/);
	return field ? int(field[2]) : 0;
}

function tmp_free_kb() {
	let child = popen('df -k /tmp 2>/dev/null | awk \'NR==2 {print $4}\'', 'r');
	if (!child) return 0;
	let kb = int(trim(child.read('all') || '0'));
	child.close();
	return kb > 0 ? kb : 0;
}

export function firmware_capacity_check(file_bytes, phase) {
	phase = lc(trim(phase || 'upload'));
	let mem = mem_available_kb();
	let tmp = tmp_free_kb();
	let image_kb = int((file_bytes + 1023) / 1024);
	// Verification and unified BIN apply use the already staged file.
	let need_mem = (phase == 'upload' ? image_kb : 0) + MEM_VERIFY_EXTRA_KB;
	let need_tmp = (phase == 'verify' || phase == 'apply_in_place' ? 0 : image_kb) + TMP_MIN_EXTRA_KB;
	if (file_bytes <= 0 || file_bytes > FIRMWARE_MAX_BYTES)
		return { ok: false, code: 'VALIDATION', message: '固件文件不能超过 8M', memAvailableKb: mem, tmpFreeKb: tmp };
	if (tmp < need_tmp)
		return { ok: false, code: 'LOW_TMP', message: 'tmpfs 空间不足', needTmpKb: need_tmp, tmpFreeKb: tmp, memAvailableKb: mem };
	if (mem < need_mem)
		return { ok: false, code: 'LOW_MEMORY', message: '系统可用内存不足', needMemKb: need_mem, memAvailableKb: mem, tmpFreeKb: tmp };
	return { ok: true, memAvailableKb: mem, tmpFreeKb: tmp, needMemKb: need_mem, needTmpKb: need_tmp, phase: phase };
};

function ensure_dirs() {
	mkdir(JOB_ROOT, 0700);
	mkdir(JOB_DIR, 0700);
}

function new_job_id() {
	let child = popen('hexdump -n 8 -e \'1/1 "%02x"\' /dev/urandom 2>/dev/null', 'r');
	let hex = child ? trim(child.read('all') || '') : '';
	child?.close();
	if (!match(hex, /^[0-9a-f]{16}$/))
		hex = sprintf('%016x', time());
	return hex;
}

function job_meta_path(id) {
	return JOB_DIR + '/' + id + '.json';
}

function job_image_path(id) {
	return JOB_DIR + '/' + id + '.mp716upd';
}

function load_json(path) {
	try {
		return json(readfile(path) || '{}');
	} catch (e) {
		return null;
	}
}

function write_json_file(path, row) {
	let temporary = path + '.new';
	if (writefile(temporary, sprintf('%J\n', row)) == null ||
	    !chmod(temporary, 0600) || !rename(temporary, path)) {
		unlink(temporary);
		return false;
	}
	return true;
};

function store_job(job) {
	if (!write_json_file(job_meta_path(job.job_id), job))
		return false;
	let pointer = load_json(ACTIVE_JOB);
	if (pointer?.job_id == job.job_id || write_json_file(ACTIVE_JOB, { job_id: job.job_id }))
		return true;
	unlink(job_meta_path(job.job_id));
	return false;
};

/* mp716-sysupgrade 在 CGI 返回 submitted 之后才失败，结果只能经此文件回传 */
function reconcile_apply_result(job) {
	if (!job || index(['submitted', 'applying'], job.phase) < 0 || !stat(APPLY_RESULT))
		return job;
	let row = load_json(APPLY_RESULT);
	if (type(row) != 'object' || !row?.error)
		return job;
	job.phase = 'failed';
	job.updated_at = time();
	job.apply_report = row;
	job.message = '升级失败：' + (row?.detail || row?.error || '刷写失败');
	return job;
}

function load_active_job() {
	let row = load_json(ACTIVE_JOB);
	if (type(row) != 'object' || !row?.job_id) return null;
	return reconcile_apply_result(load_json(job_meta_path(row.job_id)));
}

export function firmware_job_busy() {
	let phase = load_active_job()?.phase || '';
	return index(['queued', 'verifying', 'submitted', 'applying', 'rebooting'], phase) >= 0;
};

export function job_get(id) {
	if (!match(id || '', /^[0-9a-f]{16}$/)) return null;
	let job = load_active_job();
	return job?.job_id == id ? job : null;
};

export function job_clear_apply_result() {
	if (stat(APPLY_RESULT)) unlink(APPLY_RESULT);
};

export function with_job_lock(callback) {
	ensure_dirs();
	/* O_CLOEXEC prevents the detached apply worker from inheriting the lock. */
	let lock = open(JOB_LOCK, 'ae', 0600);
	if (!lock)
		return { error: { code: 'INTERNAL', message: '无法打开升级任务锁' } };
	if (!lock.lock('xn')) {
		lock.close();
		return { error: { code: 'DEVICE_BUSY', message: '升级任务忙' } };
	}
	let result;
	try { result = callback(); }
	catch (e) {
		lock.close();
		return { error: { code: 'INTERNAL', message: e.message || sprintf('%s', e) } };
	}
	lock.close();
	return result;
};

function job_age(job) {
	return job.started_uptime != null ? clock(true)[0] - job.started_uptime : time() - job.created_at;
}

export function job_can_apply(job) {
	return job?.phase == 'verified' && job_age(job) < VERIFIED_TTL && !!stat(job.path);
};

export function job_mark_phase(id, phase, extra) {
	/* Mutations run under the lock. Ignore the worker result here; status reconciles it separately. */
	let job = load_json(job_meta_path(id));
	if (job?.job_id != id) return false;
	job.phase = phase;
	job.updated_at = time();
	if (type(extra) == 'object')
		for (let k, v in extra)
			job[k] = v;
	return store_job(job);
};

function cleanup_job(job) {
	if (!job) return;
	unlink(ACTIVE_JOB);
	unlink(job_image_path(job.job_id));
	unlink(job_meta_path(job.job_id));
}

export function job_cleanup(id) {
	return with_job_lock(() => {
		let job = id ? job_get(id) : load_active_job();
		if (job && index(['submitted', 'applying', 'rebooting'], job.phase) < 0)
			cleanup_job(job);
	});
};

function parse_verify_report(raw, status, require_no_flash, allow_stock014) {
	let report;
	try {
		report = json(raw || '');
	} catch (e) {
		return { error: '固件校验器返回无效结果' };
	}
	if (status != 0 || report?.ok != true)
		return { error: report?.detail || report?.error || '固件校验失败', report: report };
	let signed = report?.signature_checked == true;
	let stock = report?.stock_014_verified == true;
	if (!signed && !(allow_stock014 == true && stock))
		return { error: report?.detail || report?.error || '固件校验失败', report: report };
	if (require_no_flash && report?.flash_write != false)
		return { error: '验证模式不得刷写 Flash', report: report };
	return { report: report };
}

function run_stock014_check(path, require_no_flash) {
	if (!stat('/usr/sbin/mp716-stock-014-verify'))
		return null;
	let child = popen('/usr/sbin/mp716-stock-014-verify ' + shellquote(path), 'r');
	if (!child) return null;
	let raw = child.read('all');
	let status = child.close();
	let parsed = parse_verify_report(raw, status, require_no_flash, true);
	return parsed.error ? null : parsed;
}

function run_check(path, require_no_flash, allow_downgrade) {
	if (allow_downgrade == true) {
		let stock = run_stock014_check(path, require_no_flash);
		if (stock?.report) return stock;
	}
	let timeout = '/bin/busybox timeout -s KILL ' + VERIFY_TIMEOUT + ' ';
	let downgrade = allow_downgrade == true ? ' --allow-downgrade' : '';
	let child = popen(timeout + '/usr/sbin/mp716-upgraded check --image ' + shellquote(path) +
		' --meminfo /proc/meminfo --require-memory' + downgrade, 'r');
	if (child) {
		let raw = child.read('all');
		let status = child.close();
		try {
			json(raw || '');
			return parse_verify_report(raw, status, require_no_flash, allow_downgrade == true);
		} catch (e) { }
	}
	// The legacy verifier stages stdin again. Use the file-based verifier when installed.
	if (stat('/usr/sbin/mp716-upgraded'))
		return { error: '固件校验器未返回结果' };
	child = popen(timeout + '/usr/sbin/mp716-package-verify < ' + shellquote(path), 'r');
	if (!child) return { error: '无法启动固件校验器' };
	return parse_verify_report(child.read('all'), child.close(), require_no_flash, allow_downgrade == true);
}

export function reverify_job_image(job) {
	if (!job?.job_id || !stat(job.path))
		return { error: '任务镜像不存在' };
	let info = stat(job.path);
	if (type(info.size) == 'int' && job.size > 0 && info.size != job.size)
		return { error: '镜像已被替换或截断' };
	let check = run_check(job.path, true, job.factory_recovery == true);
	if (check.error) return check;
	let sig = check.report?.payload_sha256 || check.report?.sha256 || '';
	if (length(job.payload_sha256) && sig && job.payload_sha256 != sig)
		return { error: '镜像摘要不匹配' };
	return check;
};

function verify_staged_job(job) {
	let cap = firmware_capacity_check(job.size, 'verify');
	job.capacity.after = cap;
	if (!cap.ok)
		return { error: cap };
	let check = reverify_job_image(job);
	if (check.error) {
		let low_memory = check.report?.error == 'low_memory';
		return { error: { code: low_memory ? 'LOW_MEMORY' : 'VALIDATION',
			message: check.error, details: check.report } };
	}
	job.phase = 'verified';
	job.updated_at = time();
	job.verify_report = check.report;
	job.payload_sha256 = check.report.payload_sha256 || check.report.sha256 || '';
	if (job.factory_recovery) {
		let kind = check.report?.image_type;
		if (kind != 'factory-recovery' && kind != 'stock-014-bin')
			return { error: { code: 'VALIDATION',
				message: '请上传实测 014 原厂 .bin 或 factory-recovery 签名包',
				details: check.report } };
		if (check.report?.firmware_version != '0.14.0')
			return { error: { code: 'VALIDATION', message: '原厂恢复目标版本不是 0.14.0',
				details: check.report } };
	}
	if (!store_job(job))
		return { error: { code: 'INTERNAL', message: '无法保存固件任务' } };
	persist_web_upload_catalog(job);
	return { job: job, report: check.report };
}

function remove_orphan_images() {
	for (let orphan in glob(JOB_DIR + '/*.mp716upd') || [])
		unlink(orphan);
}

function stream_firmware_body(size, async_verify, upload_options) {
	upload_options = type(upload_options) == 'object' ? upload_options : {};
	let active = load_active_job();
	if (active && index(['queued', 'verifying', 'submitted', 'applying', 'rebooting'], active.phase) >= 0)
		return { error: { code: 'DEVICE_BUSY', message: '已有进行中的升级任务', job_id: active.job_id } };
	cleanup_job(active);
	remove_orphan_images();
	let cap = firmware_capacity_check(size, 'upload');
	if (!cap.ok) return { error: cap };
	let id = new_job_id();
	let path = job_image_path(id);
	let writer = open(path, 'wxe', 0600);
	if (!writer) return { error: { message: '无法保存固件文件' } };
	let got = 0;
	let error;
	while (got < size) {
		let n = size - got;
		if (n > STREAM_CHUNK) n = STREAM_CHUNK;
		let chunk = stdin.read(n);
		if (type(chunk) != 'string' || !length(chunk)) {
			error = '固件上传不完整';
			break;
		}
		if (writer.write(chunk) != length(chunk)) {
			error = '无法保存固件文件';
			break;
		}
		got += length(chunk);
	}
	let closed = writer.close();
	if (error || !closed || stat(path)?.size != size) {
		unlink(path);
		return { error: { message: error || '无法保存固件文件' } };
	}
	let job = {
		job_id: id, phase: 'queued', path: path, size: size,
		created_at: time(), started_uptime: clock(true)[0], capacity: { before: cap },
		factory_recovery: upload_options.factory_recovery == true,
	};
	if (async_verify) {
		if (store_job(job)) return { job: job };
		unlink(path);
		return { error: { code: 'INTERNAL', message: '无法保存固件任务' } };
	}
	let result = verify_staged_job(job);
	if (result.error) unlink(path);
	return result;
}

export function stream_firmware_upload(size, async_verify, upload_options) {
	return with_job_lock(() => stream_firmware_body(size, async_verify, upload_options));
};

function fail_verification(job, error) {
	unlink(job.path);
	job_mark_phase(job.job_id, 'failed', {
		message: error.message, verify_error: error.code, verify_report: error.details || null,
		capacity: job.capacity,
	});
}

export function run_queued_verification(id) {
	return with_job_lock(() => {
		let job = job_get(id);
		if (job?.phase != 'queued' || !job_mark_phase(id, 'verifying')) return;
		let result = verify_staged_job(job);
		if (result.error) fail_verification(job, result.error);
	});
};

export function firmware_job_tick() {
	if (!stat(JOB_DIR)) return;
	// The worker holds the lock while checking the file. Polling remains lock-free.
	let pending = with_job_lock(() => {
		let job = load_active_job();
		if (!job) {
			remove_orphan_images();
			return;
		}
		let age = job_age(job);
		if (index(['queued', 'verifying'], job.phase) >= 0 && age >= VERIFY_DEADLINE) {
			fail_verification(job, { code: 'TIMEOUT', message: '固件验签超时，请重新上传' });
		} else if (job.phase == 'queued') {
			return job.job_id;
		} else if (age >= VERIFIED_TTL && index(['verified', 'failed'], job.phase) >= 0) {
			cleanup_job(job);
		}
	});
	if (type(pending) != 'string' || !match(pending, /^[0-9a-f]{16}$/)) return;
	let worker = '/tmp/mp716-ucb/firmware-verify-task.ucb';
	if (!stat(worker)) worker = '/usr/share/mp716/firmware-verify-task.uc';
	let launcher = popen('/bin/busybox setsid /usr/bin/ucode ' + worker + ' ' + pending +
		' </dev/null >/dev/null 2>&1 &', 'r');
	launcher?.close();
};

export function job_status_payload(id) {
	let job = id ? job_get(id) : load_active_job();
	let dev = firmware_boot_result().state;
	if (!job) {
		return {
			state: id ? 'UNKNOWN' : job_public_phase('', dev),
			message: dev == 'FAILED' ? device_failure_message() : (length(dev) ? 'device state ' + dev : 'no active job'),
			deviceState: dev || null,
		};
	}
	let expired = job.phase == 'verified' && !job_can_apply(job);
	let state = expired ? 'FAILED' : job_public_phase(job.phase, dev);
	let msg = '验签完成';
	if (state == 'QUEUED') msg = '固件已上传，等待验签';
	if (state == 'VERIFYING') msg = '正在校验固件签名';
	if (state == 'SUBMITTED') msg = '升级已提交';
	if (state == 'APPLYING') msg = '正在刷写';
	if (state == 'REBOOTING') msg = '设备重启核验中';
	if (state == 'BOOT_CONFIRMED') msg = '新版本已确认';
	if (state == 'FAILED') msg = expired ? '验签任务已过期，请重新上传' :
		job.message || (dev == 'FAILED' ? device_failure_message() : '升级失败');
	return {
		state: state,
		taskId: job.job_id,
		job_id: job.job_id,
		message: msg,
		ts: job.updated_at || job.created_at,
		deviceState: dev || null,
		verification: job.verify_report || null,
		verificationError: job.verify_error || null,
		capacity: job.capacity || null,
		applyReport: job.apply_report || null,
	};
};

export function job_mark_boot_confirmed() {
	return with_job_lock(() => {
		let active = load_active_job();
		if (active?.phase == 'rebooting')
			job_mark_phase(active.job_id, 'boot_confirmed');
	});
};
