'use strict';
import { upload_date_for_version } from '/usr/share/mp716/build-meta.uc';

const record = 'expected_custom_firmware=1.0.22\n' +
	'payload_sha256=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n' +
	'job_id=0123456789abcdef\n';
const upload = record + 'uploaded_at=1796284800\n';
assert(upload_date_for_version(upload, '1.0.22') == '2026-12-03 16:00:00', 'UTC upload time is displayed in Beijing time');
assert(upload_date_for_version(upload, '1.0.21') == '', 'a different installed version has no upload time');
assert(upload_date_for_version(upload + 'uploaded_at=1\n', '1.0.22') == '', 'duplicate time is ambiguous');
assert(upload_date_for_version(record, '1.0.22') == '', 'missing time stays blank');
assert(upload_date_for_version(record + 'uploaded_at=0\n', '1.0.22') == '', 'an invalid epoch stays blank');
print('firmware upload time tests passed\n');
