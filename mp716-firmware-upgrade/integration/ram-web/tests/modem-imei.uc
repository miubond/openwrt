import { parse_qmi_imei, read_modem_imei, select_qmi_device } from '/usr/share/mp716/modem-imei.uc';

function check(condition, label) {
	if (!condition) die('FAIL ' + label);
}

check(parse_qmi_imei('"490154203237518"\n') == '490154203237518', 'uqmi_json_string');
check(parse_qmi_imei('"490154203237519"') == '', 'uqmi_rejects_bad_check_digit');
check(parse_qmi_imei('"No device"') == '', 'uqmi_rejects_error');
check(parse_qmi_imei('"490154203237518"\n"490154203237518"') == '', 'uqmi_rejects_multiple_results');
check(select_qmi_device(['/dev/cdc-wdm0'], '') == '/dev/cdc-wdm0', 'select_single_qmi');
check(select_qmi_device(['/dev/cdc-wdm0', '/dev/cdc-wdm1'], '') == '', 'ambiguous_qmi_is_unselected');
check(select_qmi_device(['/dev/cdc-wdm0', '/dev/cdc-wdm1'], '/dev/cdc-wdm1') == '/dev/cdc-wdm1', 'select_configured_qmi');
check(select_qmi_device(['/dev/cdc-wdm0'], '/dev/cdc-wdm1') == '', 'missing_configured_qmi');
check(read_modem_imei('/dev/ttyS0', '') == '', 'refuse_console');
check(read_modem_imei('/dev/ttyUSB0', '/dev/cdc-wdm0') == '', 'refuse_ambiguous_configuration');
check(read_modem_imei('', '/dev/cdc-wdm0; reboot') == '', 'refuse_invalid_qmi_path');

print('modem IMEI tests passed (11 cases)\n');
