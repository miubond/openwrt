'use strict';
import { mkdir, stat, writefile } from 'fs';
import { firmware_job_tick, job_can_apply, job_mark_phase, job_status_payload } from '/usr/share/mp716/firmware-job.uc';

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
