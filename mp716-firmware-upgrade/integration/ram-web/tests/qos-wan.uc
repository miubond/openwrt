import { active_wan_device } from '/usr/share/mp716/network-values.uc';

function assert(ok, name) {
	if (!ok) die('FAIL ' + name);
}

let wan = { up: true, metric: 10, l3_device: 'pppoe-wan', device: 'eth0.2' };
let usb = { up: true, metric: 20, device: 'usb0' };
let bus = { call: (name) => name == 'network.interface.wan' ? wan : usb };

assert(active_wan_device(bus) == 'pppoe-wan', 'wired_wan_selects_l3_device');
wan.up = false;
assert(active_wan_device(bus) == 'usb0', 'usb_wan_selected_when_wired_is_down');
wan.up = true;
usb.metric = 5;
assert(active_wan_device(bus) == 'usb0', 'lowest_metric_wan_is_selected');
usb.device = 'invalid-device!';
assert(active_wan_device(bus) == 'pppoe-wan', 'invalid_wan_device_is_ignored');
wan.up = false;
assert(active_wan_device(bus) == null, 'no_usable_wan_device');

print('QoS WAN selection tests passed (5 cases)\n');
