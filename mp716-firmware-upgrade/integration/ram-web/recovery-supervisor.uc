'use strict';
/**
 * Recovery Supervisor — 软故障探测与有界服务自恢复。
 * 状态与计数仅写 tmpfs；升级/config apply 期间暂停修复。
 */
import { connect } from 'ubus';
import { cursor } from 'uci';
import { readfile, writefile, open, mkdir, chmod, stat, popen } from 'fs';
import {
	firmware_job_busy, ssh_lan_ipv4_listening, http_lan_ipv4_listening
} from '/usr/share/mp716/firmware-job.uc';
import { blocking_pending, uptime, command } from '/usr/share/mp716/admin-state.uc';
import { web_login_password_set } from '/usr/share/mp716/auth-bootstrap.uc';

export const STATE_BOOTING = 'BOOTING';
export const STATE_INITIALIZING = 'INITIALIZING';
export const STATE_CHECKING = 'CHECKING';
export const STATE_HEALTHY = 'HEALTHY';
export const STATE_DEGRADED = 'DEGRADED';
export const STATE_SAFE_MODE = 'SAFE_MODE';
export const STATE_RECOVERY_REQUIRED = 'RECOVERY_REQUIRED';
export const STATE_UPGRADING = 'UPGRADING';

const RUNTIME = '/tmp/mp716-recovery';
const STATE_FILE = RUNTIME + '/state.json';
const AUDIT_LOG = '/var/log/mp716-recovery.log';
const MAX_RESTARTS = 3;
const BACKOFF = [30, 60, 120];
const REPAIR_SERVICES = ['uhttpd', 'dropbear', 'dnsmasq', 'rpcd'];

function log_audit(line) {
	let log = open(AUDIT_LOG, 'a');
	if (!log) return;
	log.write(sprintf('[%d] %s\n', time(), line));
	log.close();
}

function mem_available_kb() {
	let m = match(readfile('/proc/meminfo') || '', /(^|\n)MemAvailable:[ \t]+([0-9]+)/);
	return m ? int(m[2]) : 0;
}

function overlay_available_kb() {
	let out = trim(command("df -k /overlay 2>/dev/null | tail -n 1 | awk '{print $4}'").output);
	return int(out || 0);
}

function in_failsafe() {
	if (stat('/tmp/.failsafe')) return true;
	let cmd = readfile('/proc/cmdline') || '';
	return index(cmd, 'failsafe') >= 0 || index(cmd, 'safe_mode') >= 0;
}

function service_running(bus, name, instance) {
	let list = bus.call('service', 'list', { name: name, verbose: true });
	if (!list || !list[name] || !list[name].instances) return false;
	for (let key, row in list[name].instances) {
		if (instance && key != instance) continue;
		if (row.running && int(row.pid) > 1) return true;
	}
	return false;
}

function probe_web(bus) {
	let static_ok = !!stat('/www/index.html');
	if (!static_ok) return { ok: false, reason: 'uhttpd_or_static' };
	let lan = bus.call('network.interface.lan', 'status', {});
	let listeners = readfile('/proc/net/tcp', 65536);
	if (!http_lan_ipv4_listening(lan, listeners))
		return { ok: false, reason: service_running(bus, 'uhttpd', null) ? 'http_not_listening' : 'uhttpd_or_static' };
	/* 勿探测需 Bearer 的 API；prelogin 与 Web 登录页同源且不鉴权 */
	let wget = stat('/usr/bin/wget') ? '/usr/bin/wget' : (stat('/bin/wget') ? '/bin/wget' : '');
	if (!wget) return { ok: false, reason: 'wget_missing' };
	let child = popen(wget + ' -q -T 12 -O - http://127.0.0.1/cgi-bin/mp716/auth/prelogin 2>/dev/null', 'r');
	if (!child) return { ok: false, reason: 'wget_failed' };
	let body = trim(child.read('all') || '');
	let code = child.close();
	if (code != 0) return { ok: false, reason: 'prelogin_http' };
	try {
		let j = json(body);
		return { ok: j.ok == true, reason: j.ok ? '' : 'prelogin_not_ok' };
	} catch (e) {
		return { ok: false, reason: 'prelogin_json' };
	}
}

function ensure_uhttpd_tls_material() {
	let cert = '/etc/uhttpd.crt';
	let key = '/etc/uhttpd.key';
	if (stat(cert) && stat(key)) return true;
	if (stat('/rom/etc/uhttpd.crt') && stat('/rom/etc/uhttpd.key'))
		return command('cp /rom/etc/uhttpd.crt ' + cert + ' && cp /rom/etc/uhttpd.key ' + key).code == 0;
	return true;
}

function repair_uhttpd() {
	ensure_uhttpd_tls_material();
	command('/etc/init.d/uhttpd stop >/dev/null 2>&1');
	command('/etc/init.d/uhttpd start >/dev/null 2>&1');
	command('sleep 2');
}

function probe_auth(c) {
	return { ok: web_login_password_set(c, readfile('/etc/shadow') || ''), reason: 'auth_unset' };
}

function probe_dnsmasq(bus) {
	return { ok: service_running(bus, 'dnsmasq', null), reason: 'dnsmasq_down' };
}

function probe_wan(bus) {
	let wan = bus.call('network.interface.wan', 'status', {});
	if (!wan) return null;
	return wan.up == true;
}

export function recovery_probe(bus, c) {
	bus = bus ?? connect();
	c = c ?? cursor();
	let web = probe_web(bus);
	let auth = probe_auth(c);
	let lan = bus.call('network.interface.lan', 'status', {});
	return {
		ts: time(),
		uptimeSec: uptime(),
		failsafe: in_failsafe(),
		overlayAvailableKb: overlay_available_kb(),
		memoryAvailableKb: mem_available_kb(),
		webHealthy: web.ok,
		authHealthy: auth.ok,
		sshHealthy: service_running(bus, 'dropbear', null) &&
			ssh_lan_ipv4_listening(lan, readfile('/proc/net/tcp', 65536)),
		lanHealthy: lan?.up == true && length(lan['ipv4-address'] || []) > 0,
		wanHealthy: probe_wan(bus),
		dnsHealthy: probe_dnsmasq(bus).ok,
		configRollbackPending: !!blocking_pending(),
		detail: {
			web: web.reason,
			auth: auth.ok ? '' : auth.reason,
		},
	};
};

export function derive_operational_state(probe, upgrading) {
	if (upgrading) return STATE_UPGRADING;
	if (probe.failsafe) return STATE_SAFE_MODE;
	if (probe.uptimeSec < 45) return STATE_BOOTING;
	if (probe.uptimeSec < 120) return STATE_INITIALIZING;
	if (!probe.webHealthy && !probe.lanHealthy) return STATE_RECOVERY_REQUIRED;
	if (probe.webHealthy && probe.authHealthy && probe.sshHealthy && probe.lanHealthy && probe.dnsHealthy)
		return STATE_HEALTHY;
	return STATE_DEGRADED;
};

function load_repairs() {
	mkdir(RUNTIME, 0700);
	let raw = readfile(STATE_FILE);
	if (!raw) return { restarts: {}, nextAllowed: {} };
	try {
		let j = json(raw);
		return { restarts: j.restarts || {}, nextAllowed: j.nextAllowed || {} };
	} catch (e) {
		return { restarts: {}, nextAllowed: {} };
	}
}

function store_state(payload, repairs) {
	mkdir(RUNTIME, 0700);
	chmod(RUNTIME, 0700);
	let body = { ...payload, restarts: repairs.restarts, nextAllowed: repairs.nextAllowed };
	writefile(STATE_FILE, sprintf('%J', body));
}

function maybe_repair(probe, repairs, bus) {
	if (firmware_job_busy()) return probe;
	let pending = blocking_pending();
	if (pending && pending.phase == 'applying') return probe;
	let now = uptime();
	let targets = [];
	let webReason = probe.detail?.web || '';
	if (!probe.webHealthy && (
		webReason == 'http_not_listening' || webReason == 'uhttpd_or_static' || webReason == 'wget_missing'))
		push(targets, 'uhttpd');
	if (!probe.sshHealthy && probe.lanHealthy) push(targets, 'dropbear');
	if (!probe.dnsHealthy) push(targets, 'dnsmasq');
	if (!probe.authHealthy && probe.webHealthy) push(targets, 'rpcd');
	for (let svc in targets) {
		if (index(REPAIR_SERVICES, svc) < 0) continue;
		let count = int(repairs.restarts[svc] || 0);
		let next = int(repairs.nextAllowed[svc] || 0);
		if (count >= MAX_RESTARTS) continue;
		if (now < next) continue;
		log_audit('restart ' + svc + ' attempt=' + sprintf('%d', count + 1));
		if (svc == 'uhttpd') repair_uhttpd();
		else command('/etc/init.d/' + svc + ' restart >/dev/null 2>&1');
		repairs.restarts[svc] = count + 1;
		repairs.nextAllowed[svc] = now + BACKOFF[min(count, length(BACKOFF) - 1)];
		if (svc == 'uhttpd') {
			let web = probe_web(bus);
			probe.webHealthy = web.ok;
			probe.detail.web = web.reason;
			if (web.ok) {
				repairs.restarts.uhttpd = 0;
				repairs.nextAllowed.uhttpd = 0;
				log_audit('uhttpd repair ok');
			}
		}
	}
	return probe;
}

export function recovery_supervisor_tick() {
	let upgrading = firmware_job_busy();
	let bus = connect();
	let probe = recovery_probe(bus, cursor());
	let repairs = load_repairs();
	let lastReason = '';
	let repair_web = !probe.webHealthy && (
		probe.uptimeSec >= 120 ||
		(probe.uptimeSec >= 60 && (
			probe.detail?.web == 'http_not_listening' || probe.detail?.web == 'uhttpd_or_static' ||
			probe.detail?.web == 'wget_missing'))
	);
	if (!upgrading && (probe.uptimeSec >= 120 || repair_web))
		probe = maybe_repair(probe, repairs, bus);
	let operational = derive_operational_state(probe, upgrading);
	if (operational == STATE_HEALTHY) {
		repairs.restarts = {};
		repairs.nextAllowed = {};
	}
	if (operational == STATE_RECOVERY_REQUIRED)
		lastReason = 'management_unreachable';
	else if (operational == STATE_DEGRADED)
		lastReason = 'partial_services';
	let payload = {
		operationalState: operational,
		recoveryMode: probe.failsafe,
		lastRecoveryReason: lastReason,
		probe: probe,
	};
	store_state(payload, repairs);
	return payload;
};

/** 供 cloud-report 合并上报（未接入前仅本地 JSON） */
export function recovery_telemetry() {
	let raw = readfile(STATE_FILE);
	if (!raw) return null;
	try {
		let s = json(raw);
		let p = s.probe || {};
		return {
			system_health: s.operationalState,
			boot_state: s.operationalState,
			web_healthy: p.webHealthy == true ? 1 : (p.webHealthy == false ? 0 : null),
			auth_healthy: p.authHealthy == true ? 1 : (p.authHealthy == false ? 0 : null),
			ssh_healthy: p.sshHealthy == true ? 1 : (p.sshHealthy == false ? 0 : null),
			lan_healthy: p.lanHealthy == true ? 1 : (p.lanHealthy == false ? 0 : null),
			wan_healthy: p.wanHealthy,
			overlay_available_kb: p.overlayAvailableKb,
			memory_available_kb: p.memoryAvailableKb,
			recovery_mode: s.recoveryMode ? 1 : 0,
			last_recovery_reason: s.lastRecoveryReason || '',
			config_rollback_pending: p.configRollbackPending ? 1 : 0,
		};
	} catch (e) {
		return null;
	}
};

export function route_recovery_supervisor(bus, method, path, body, owner) {
	if (path != 'system/recovery/status') return null;
	if (method != 'GET') return { error: 'VALIDATION', message: '仅支持 GET' };
	if (!match(owner || '', /^[a-f0-9]{32}$/)) return { error: 'VALIDATION', message: '无效会话' };
	let snap = readfile(STATE_FILE);
	if (!snap) recovery_supervisor_tick();
	snap = readfile(STATE_FILE);
	try {
		return { data: json(snap || '{}') };
	} catch (e) {
		return { data: { operationalState: STATE_CHECKING, probe: recovery_probe(bus, cursor()) } };
	}
};
