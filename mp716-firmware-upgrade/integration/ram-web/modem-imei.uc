'use strict';
import { basename, glob, lstat, popen, readlink } from 'fs';
import { report_imei } from '/usr/share/mp716/cloud-report-lib.uc';

const QMI_DEVICE = /^\/dev\/cdc-wdm[0-9]+$/;
const AT_PORT = /^\/dev\/tty(USB|ACM)[0-9]+$/;

export function parse_qmi_imei(output) {
	let match_imei = type(output) == 'string' ? match(trim(output), /^"([0-9]{15})"$/) : null;
	return report_imei(match_imei?.[1]);
};

export function select_qmi_device(devices, preferred) {
	if (preferred) return index(devices, preferred) >= 0 ? preferred : '';
	return length(devices) == 1 ? devices[0] : '';
};

function run_query(argv) {
	// The pinned ucode accepts a command string. The only variable argument
	// is a validated device path, and each argument is quoted independently.
	let args = map(argv, (arg) => "'" + replace(arg, "'", "'\\''") + "'");
	let child = popen('/bin/busybox timeout -s KILL 8 ' + join(' ', args), 'r');
	if (!child) return '';
	let output = child.read('all');
	return child.close() == 0 ? output || '' : '';
}

export function read_modem_imei(at_port, preferred_qmi) {
	if (at_port) {
		if (preferred_qmi || !match(at_port, AT_PORT) || lstat(at_port)?.type != 'char') return '';
		return report_imei(run_query(['/usr/sbin/mp716-cloud-agent', '--read-imei', at_port]));
	}
	if (preferred_qmi && !match(preferred_qmi, QMI_DEVICE)) return '';
	let devices = [];
	for (let control in glob('/sys/class/usbmisc/cdc-wdm*') || []) {
		let node = '/dev/' + basename(control);
		let driver = readlink(control + '/device/driver');
		if (match(node, QMI_DEVICE) && lstat(node)?.type == 'char' && driver && basename(driver) == 'qmi_wwan')
			push(devices, node);
	}
	let node = select_qmi_device(devices, preferred_qmi);
	return node ? parse_qmi_imei(run_query(['/sbin/uqmi', '-d', node, '--get-imei'])) : '';
};
