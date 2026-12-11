'use strict';
import {
	derive_operational_state,
	STATE_BOOTING,
	STATE_INITIALIZING,
	STATE_DEGRADED,
	STATE_HEALTHY,
	STATE_SAFE_MODE,
	STATE_UPGRADING,
	STATE_RECOVERY_REQUIRED
} from '/usr/share/mp716/recovery-supervisor.uc';

let passed = [];
function assert(ok, name) {
	if (!ok) die(name);
	push(passed, name);
}

let base = {
	uptimeSec: 200,
	failsafe: false,
	webHealthy: true,
	authHealthy: true,
	sshHealthy: true,
	lanHealthy: true,
	dnsHealthy: true,
};

assert(derive_operational_state(base, true) == STATE_UPGRADING, 'upgrading_overrides');
assert(derive_operational_state({ ...base, failsafe: true }, false) == STATE_SAFE_MODE, 'failsafe');
assert(derive_operational_state({ ...base, uptimeSec: 10 }, false) == STATE_BOOTING, 'booting');
assert(derive_operational_state({ ...base, uptimeSec: 119, webHealthy: false, lanHealthy: false }, false) ==
	STATE_INITIALIZING, 'failure_during_boot_grace_period');
assert(derive_operational_state(base, false) == STATE_HEALTHY, 'healthy');
assert(
	derive_operational_state({ ...base, dnsHealthy: false }, false) == STATE_DEGRADED,
	'degraded_dns'
);
assert(derive_operational_state({ ...base, webHealthy: false }, false) == STATE_DEGRADED, 'degraded_web');
assert(derive_operational_state({ ...base, lanHealthy: false }, false) == STATE_DEGRADED, 'degraded_lan');
assert(
	derive_operational_state({ ...base, webHealthy: false, lanHealthy: false }, false) ==
		STATE_RECOVERY_REQUIRED,
	'recovery_required'
);

printf('%J\n', { passed: passed, fixture_only: true });
