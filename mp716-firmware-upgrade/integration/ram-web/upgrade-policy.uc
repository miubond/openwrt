'use strict';
/**
 * MP716 固件刷写策略：development | laboratory | production
 * 禁止仅靠前端或 allow-flash-upgrade 冒充生产可刷。
 */
import { readfile, stat, popen } from 'fs';

const POLICIES = ['development', 'laboratory', 'production'];

function trim_file(path) {
	let raw = readfile(path);
	return raw ? trim(raw) : '';
}

export function upgrade_policy() {
	let raw = lc(trim_file('/etc/mp716-upgrade/upgrade-policy'));
	if (index(POLICIES, raw) < 0)
		return 'development';
	return raw;
};

function platform_confirmed() {
	return trim_file('/etc/mp716-upgrade/platform') == 'confirmed';
}

export function flash_gate_confirmed() {
	return platform_confirmed() &&
		trim_file('/etc/mp716-upgrade/flash-gate') == 'serial-recovery-verified';
};

export function firmware_verifier_present() {
	return !!(stat('/usr/sbin/mp716-upgraded') || stat('/usr/sbin/mp716-package-verify'));
};

function production_signing_key_verified() {
	let expected = trim_file('/etc/mp716-upgrade/production-release.sha256');
	if (!match(expected, /^[0-9a-f]{64}$/))
		return false;
	let pub = stat('/etc/mp716-upgrade/upgrade.pub');
	if (pub?.size != 32)
		return false;
	let process = popen('/usr/bin/sha256sum /etc/mp716-upgrade/upgrade.pub', 'r');
	if (!process)
		return false;
	let line = process.read('all') || '';
	return process.close() == 0 && split(line, ' ')[0] == expected;
}

function recovery_waiver_approved() {
	return trim_file('/etc/mp716-upgrade/recovery-policy') == 'operator-waived';
}

function production_gate_approved() {
	let gate = trim_file('/etc/mp716-upgrade/flash-gate');
	return platform_confirmed() && (gate == 'serial-recovery-verified' ||
		(gate == 'operator-approved' && recovery_waiver_approved()));
}

export function firmware_flash_allowed() {
	if (!firmware_verifier_present())
		return false;
	let policy = upgrade_policy();
	if (policy == 'production')
		return !!stat('/usr/sbin/mp716-upgraded') && !!stat('/usr/sbin/mp716-sysupgrade') &&
			production_gate_approved() && production_signing_key_verified();
	if (policy == 'laboratory')
		return !!stat('/etc/mp716/allow-flash-upgrade') || flash_gate_confirmed();
	/* development：仅显式实验室开关 */
	return !!stat('/etc/mp716/allow-flash-upgrade');
};

export function factory_recovery_enabled() {
	if (!!stat('/etc/mp716/allow-factory-recovery'))
		return true;
	/* 生产：与 Web 自研刷写同一刷写门；不必单独 touch allow-factory-recovery */
	if (upgrade_policy() == 'production' && firmware_flash_allowed())
		return true;
	return false;
};

export function firmware_policy_payload() {
	let policy = upgrade_policy();
	let flash = firmware_flash_allowed();
	return {
		upgradePolicy: policy,
		flashUpgradeEnabled: flash,
		validationOnly: firmware_verifier_present() && !flash,
		hardwareValidated: platform_confirmed(),
		recoveryVerified: flash_gate_confirmed(),
		recoveryWaived: policy == 'production' && recovery_waiver_approved(),
		productionFlashReady: policy == 'production' && flash,
	};
};
