'use strict';
import { readfile, writefile, chmod, mkdir, stat, rename, unlink } from 'fs';

function first_line(raw) {
	let text = raw || '';
	let n = index(text, '\n');
	return trim(n >= 0 ? substr(text, 0, n) : text);
}

function format_local(unix) {
	if (type(unix) != 'int' || unix <= 0) return '';
	let t = localtime(unix);
	if (!t) return '';
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d', t.year, t.mon, t.mday, t.hour, t.min, t.sec);
}

function stamp_from_mtime(path) {
	let info = stat(path);
	if (!info || type(info.mtime) != 'int' || info.mtime <= 0) return '';
	return format_local(info.mtime);
}

export function record_firmware_installed() {
	mkdir('/etc/mp716-upgrade', 0755);
	let stamp = format_local(time());
	if (!stamp) return '';
	writefile('/etc/mp716-upgrade/installed.at', stamp + '\n');
	chmod('/etc/mp716-upgrade/installed.at', 0644);
	// no-keep sysupgrade 会清 overlay；子进程刷写前从该文件带进 pending 包。
	writefile('/tmp/mp716-firmware-installed.at', stamp + '\n');
	chmod('/tmp/mp716-firmware-installed.at', 0644);
	return stamp;
};

export function firmware_version() {
	for (let path in ['/rom/etc/mp716-build.version', '/etc/mp716-build.version']) {
		let version = first_line(readfile(path) || '');
		if (match(version, /^[0-9]+\.[0-9]+\.[0-9]+$/)) return version;
	}
	for (let path in ['/rom/etc/mp716-upgrade/device.profile', '/etc/mp716-upgrade/device.profile']) {
		let m = match(readfile(path) || '', /installed_custom_firmware=([^\n]+)/);
		if (m) return m[1];
	}
	return 'unknown';
};

function image_build_stamp() {
	for (let path in ['/rom/etc/mp716-build.date', '/etc/mp716-build.date']) {
		let raw = first_line(readfile(path) || '');
		let parts = match(raw, /^([0-9]{4})-([0-9]{2})-([0-9]{2})[ T]([0-9]{2}):([0-9]{2}):([0-9]{2})(Z)?$/);
		if (parts) {
			let stamp = format_local(timegm({
				year: int(parts[1]), mon: int(parts[2]), mday: int(parts[3]),
				hour: int(parts[4]), min: int(parts[5]), sec: int(parts[6]),
			}));
			if (stamp) return stamp;
		}
		if (match(raw, /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/)) return raw;
	}
	return '';
}

export function firmware_build_date() {
	try {
		// Published images store the build timestamp in UTC.
		let image = image_build_stamp();
		if (image) return image;
		for (let path in ['/rom/etc/mp716-build.version', '/etc/mp716-build.version']) {
			let stamp = stamp_from_mtime(path);
			if (stamp) return stamp;
		}
	} catch (e) { }
	return '';
};

const UPLOAD_PENDING = '/etc/mp716-upgrade/sysupgrade.upload';
const UPLOAD_CONFIRMED = '/etc/mp716-upgrade/uploaded.at';
const IMAGE_PROVENANCE_JOB = '000000000000c0de';

function upload_fields(raw) {
	let fields = {};
	for (let line in split(raw || '', '\n')) {
		let item = match(line, /^(state|expected_custom_firmware|payload_sha256|uploaded_at|job_id|provenance)=(.*)$/);
		if (!item) continue;
		if (fields[item[1]] != null) return {};
		fields[item[1]] = item[2];
	}
	return fields;
}

function image_build_epoch_utc() {
	for (let path in ['/rom/etc/mp716-build.date', '/etc/mp716-build.date']) {
		let raw = first_line(readfile(path) || '');
		let parts = match(raw, /^([0-9]{4})-([0-9]{2})-([0-9]{2})[ T]([0-9]{2}):([0-9]{2}):([0-9]{2})$/);
		if (!parts) continue;
		let epoch = timegm({
			year: int(parts[1]), mon: int(parts[2]), mday: int(parts[3]),
			hour: int(parts[4]), min: int(parts[5]), sec: int(parts[6]),
		});
		if (type(epoch) == 'int' && epoch > 0) return epoch;
	}
	return 0;
}

export function upload_date_for_version(raw, version) {
	let record = upload_fields(raw);
	if (record.expected_custom_firmware != version || !match(record.uploaded_at || '', /^[1-9][0-9]{0,9}$/))
		return '';
	if (record.provenance == 'image') {
		if (record.job_id != IMAGE_PROVENANCE_JOB) return '';
	} else if (!match(record.payload_sha256 || '', /^[0-9a-f]{64}$/) ||
		!match(record.job_id || '', /^[0-9a-f]{16}$/))
		return '';
	let t = gmtime(int(record.uploaded_at) + 8 * 3600);
	if (!t) return '';
	return sprintf('%04d-%02d-%02d %02d:%02d:%02d', t.year, t.mon, t.mday, t.hour, t.min, t.sec);
};

export function seed_upload_provenance_if_missing() {
	let version = firmware_version();
	if (!match(version, /^[0-9]+\.[0-9]+\.[0-9]+$/))
		return false;
	if (upload_date_for_version(readfile(UPLOAD_CONFIRMED, 512), version))
		return false;
	let epoch = image_build_epoch_utc();
	if (epoch <= 0)
		return false;
	mkdir('/etc/mp716-upgrade', 0755);
	let body = sprintf(
		'expected_custom_firmware=%s\nuploaded_at=%d\njob_id=%s\nprovenance=image\n',
		version, epoch, IMAGE_PROVENANCE_JOB);
	if (!writefile(UPLOAD_CONFIRMED, body))
		return false;
	chmod(UPLOAD_CONFIRMED, 0644);
	return true;
};

export function record_firmware_upload() {
	let raw = readfile(UPLOAD_PENDING, 512);
	let pending = upload_fields(raw);
	let state = upload_fields(readfile('/etc/mp716-upgrade/state', 1024));
	let version = firmware_version();
	if (state.state == 'SUCCESS' && pending.expected_custom_firmware == state.expected_custom_firmware &&
		pending.payload_sha256 == state.payload_sha256 &&
		upload_date_for_version(raw, version) && rename(UPLOAD_PENDING, UPLOAD_CONFIRMED))
		return true;
	if (state.state == 'SUCCESS' && state.payload_sha256 && state.expected_custom_firmware == version &&
		pending.uploaded_at && pending.job_id && pending.payload_sha256 == state.payload_sha256) {
		let body = sprintf(
			'expected_custom_firmware=%s\npayload_sha256=%s\nuploaded_at=%s\njob_id=%s\n',
			pending.expected_custom_firmware, pending.payload_sha256, pending.uploaded_at, pending.job_id);
		if (writefile(UPLOAD_CONFIRMED, body) && chmod(UPLOAD_CONFIRMED, 0644)) {
			unlink(UPLOAD_PENDING);
			return true;
		}
	}
	unlink(UPLOAD_PENDING);
	if (state.state == 'SUCCESS') {
		let confirmed = upload_fields(readfile(UPLOAD_CONFIRMED, 512));
		if (confirmed.provenance == 'image') {
			// 镜像回填；成功刷写后由 pending 覆盖，不在此处误删。
		} else if (confirmed.payload_sha256 != state.payload_sha256 ||
			confirmed.expected_custom_firmware != state.expected_custom_firmware)
			unlink(UPLOAD_CONFIRMED);
	}
	return false;
};

export function persist_web_upload_catalog(job) {
	if (!match(job?.job_id || '', /^[0-9a-f]{16}$/)) return false;
	if (!match(job?.payload_sha256 || '', /^[0-9a-f]{64}$/)) return false;
	if (type(job?.created_at) != 'int' || job.created_at <= 0) return false;
	let version = job.verify_report?.firmware_version || firmware_version();
	if (!match(version, /^[0-9]+\.[0-9]+\.[0-9]+$/)) return false;
	if (version != firmware_version()) return false;
	mkdir('/etc/mp716-upgrade', 0755);
	let body = sprintf(
		'expected_custom_firmware=%s\npayload_sha256=%s\nuploaded_at=%d\njob_id=%s\nstatus=verified\n',
		version, job.payload_sha256, job.created_at, job.job_id);
	if (!writefile(UPLOAD_CONFIRMED, body)) return false;
	chmod(UPLOAD_CONFIRMED, 0644);
	return true;
};

export function firmware_upload_date() {
	seed_upload_provenance_if_missing();
	return upload_date_for_version(readfile(UPLOAD_CONFIRMED, 512), firmware_version());
};

export function firmware_publish_meta() {
	seed_upload_provenance_if_missing();
	let version = firmware_version();
	let raw = readfile(UPLOAD_CONFIRMED, 512);
	let date = upload_date_for_version(raw, version);
	if (date) {
		let record = upload_fields(raw);
		let source = record.provenance == 'image' ? 'image' : 'upload';
		return { date: date, source: source };
	}
	let build = firmware_build_date();
	if (build) return { date: build, source: 'build' };
	return { date: '', source: '' };
};

export function firmware_publish_date() {
	return firmware_publish_meta().date || '';
};

export function webui_version() {
	for (let path in [
		'/etc/mp716-web.version',
		'/rom/etc/mp716-web.version',
		'/www/mp716/WEB_VERSION.txt',
	]) {
		let v = trim(readfile(path) || '');
		if (length(v) > 0 && length(v) < 64 && index(v, '\x00') < 0)
			return v;
	}
	return '';
};
