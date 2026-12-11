'use strict';
import { mkdir, stat, writefile } from 'fs';
import { firmware_job_tick, job_can_apply, job_mark_phase, job_status_payload, ssh_lan_ipv4_listening } from '/usr/share/mp716/firmware-job.uc';
import { factory_recovery_apply_error } from '/usr/share/mp716/firmware-apply.uc';

const confirmed = { factory_recovery: true, confirmToken: 'RESTORE_STOCK_014' };
assert(factory_recovery_apply_error(false, null, false) == null, 'ordinary apply needs no recovery authorization');
assert(factory_recovery_apply_error(true, null, true)?.code == 'VALIDATION', 'ordinary apply rejects recovery jobs');
assert(factory_recovery_apply_error(false, confirmed, true)?.code == 'VALIDATION', 'recovery rejects ordinary jobs');
assert(factory_recovery_apply_error(true, confirmed, false)?.code == 'FORBIDDEN', 'recovery requires the device switch');
assert(factory_recovery_apply_error(true, { factory_recovery: true }, true)?.code == 'VALIDATION', 'recovery requires confirmation');
assert(factory_recovery_apply_error(true, confirmed, true) == null, 'recovery accepts switch and confirmation together');

const lan = { up: true, 'ipv4-address': [{ address: '192.168.199.1' }] };
const ipv4_listen = '  1: 01C7A8C0:0016 00000000:0000 0A 00000000:00000000';
const ipv4_wildcard = replace(ipv4_listen, '01C7A8C0', '00000000');
assert(ssh_lan_ipv4_listening(lan, ipv4_listen), 'LAN IPv4 listener is ready');
assert(ssh_lan_ipv4_listening(lan, ipv4_wildcard), 'IPv4 wildcard covers the active LAN address');
assert(!ssh_lan_ipv4_listening(lan, replace(ipv4_listen, '01C7A8C0', '0100007F')), 'loopback does not cover LAN');
assert(!ssh_lan_ipv4_listening(lan, replace(ipv4_listen, '01C7A8C0', '7500FB0A')), 'WAN IPv4 does not cover LAN');
assert(!ssh_lan_ipv4_listening(lan, replace(ipv4_listen, '01C7A8C0', '00000000000000000000000000000000')), 'IPv6 does not cover LAN IPv4');
assert(!ssh_lan_ipv4_listening(lan, replace(ipv4_listen, ' 0A ', ' 01 ')), 'an established connection is not a listener');
assert(!ssh_lan_ipv4_listening({ up: true }, ipv4_wildcard), 'LAN needs an assigned IPv4 address');
assert(!ssh_lan_ipv4_listening({ ...lan, up: false }, ipv4_wildcard), 'LAN needs to be up');

// The compiler's disposable chroot has no running firmware or device storage.
const root = '/tmp/mp716-upgrade';
const id = '0123456789abcdef';
const image = root + '/jobs/' + id + '.mp716upd';
const metadata = root + '/jobs/' + id + '.json';
mkdir(root, 0700);
mkdir(root + '/jobs', 0700);
writefile(image, 'fixture');
writefile(root + '/active-job.json', sprintf('%J', { job_id: id }));
const job = { job_id: id, phase: 'verified', path: image, size: 7,
	started_uptime: clock(true)[0], created_at: time() };
writefile(metadata, sprintf('%J', job));
assert(job_can_apply(job) && job_status_payload(id).state == 'VERIFIED', 'verified job is readable');
assert(job_mark_phase(id, 'queued', { started_uptime: clock(true)[0] - 121 }), 'queue state persisted');
assert(job_status_payload(id).state == 'QUEUED', 'upload acknowledgement can be polled');
firmware_job_tick();
const status = job_status_payload(id);
assert(status.state == 'FAILED' && status.verificationError == 'TIMEOUT', 'stalled verification is terminal');
assert(!stat(image), 'timed-out job releases the staged image');
