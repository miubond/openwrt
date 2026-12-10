'use strict';

import { mkdir, mkdtemp, writefile } from 'fs';
import { cursor } from 'uci';
import { stock_web_plan } from '/usr/share/mp716/stock-014-web.uc';

const work = mkdtemp('/tmp/mp716-stock-web.XXXXXX');
assert(work && mkdir(work + '/uci', 0700) && mkdir(work + '/delta', 0700), 'cannot prepare test UCI directories');
const files = {
	network: "config interface 'lan'\noption ifname 'eth0.1'\noption ipaddr '192.168.199.1'\noption netmask '255.255.255.0'\noption macaddr '02:11:22:33:44:02'\noption ignored 'legacy setting'\nconfig interface 'wan'\noption ifname 'eth0.2'\noption proto 'dhcp'\noption macaddr '02:11:22:33:44:03'\noption mtu '1499'\n",
	system: "config mode 'mode'\noption wan_type 'wired'\noption opmode '0'\nconfig system\noption hostname 'Example'\nconfig timeserver 'ntp'\noption enabled '1'\nlist server 'time.example.test'\n",
	dhcp: "config dhcp 'lan'\noption start '1'\noption limit '254'\nconfig host\noption mac '02:11:22:33:44:04'\noption ip '192.168.199.50'\noption leasetime '0'\n",
	wireless: "config wifi-device 'radio0'\noption disabled '0'\noption channel '6'\nconfig wifi-iface 'example'\noption network 'lan'\noption mode 'ap'\noption ssid 'Example AP'\noption key 'example-password'\noption encryption 'psk-mixed+ccmp'\n",
	upnpd: "config upnpd 'config'\noption enable_upnp '1'\noption secure_mode '1'\nconfig perm_rule\noption action 'allow'\nconfig perm_rule\noption action 'deny'\n",
	huayi_firewall: "config firewall 'remote'\noption remote_enable '0'\nconfig firewall 'wanping'\noption wanping_en '0'\n",
};
for (let name, data in files)
	assert(writefile(work + '/uci/' + name, data) == length(data), 'cannot write stock UCI fixture');
function plan() { return stock_web_plan(cursor(work + '/uci', work + '/delta')); }

const result = plan(), values = {};
for (let i = 0; i < length(result.changes); i++)
	if (result.changes[i][0] == 'set')
		values[result.changes[i][1]] = result.changes[i][2];
assert(result.version == 1, 'unexpected migration format');
assert(values['network.lan.ipaddr'] == '192.168.199.1/24', 'management address');
assert(values['network.lan.macaddr'] == '02:11:22:33:44:02', 'LAN MAC');
assert(values['network.wan.mtu'] == '1499', 'WAN MTU');
assert(values['dhcp.lan.start'] == '2' && values['dhcp.lan.limit'] == '253', 'DHCP pool');
assert(values['dhcp.mp716_stock_0.leasetime'] == 'infinite', 'static leases');
assert(values['wireless.default_radio0.ssid'] == 'Example AP', 'SSID');
assert(values['wireless.default_radio0.key'] == 'example-password', 'Wi-Fi key');
assert(values['firewall.@rule[1].enabled'] == '0', 'WAN ping');
assert(values['network.lan.ignored'] == null && values['firewall.mp716_stock_http'] == null, 'whitelist');

for (let lan_devices in ['eth0.1 ra0', 'ra0 eth0.1']) {
	const network = replace(files.network, "option ifname 'eth0.1'", "option ifname '" + lan_devices + "'");
	assert(writefile(work + '/uci/network', network) == length(network), 'cannot write legacy LAN bridge fixture');
	assert(sprintf('%J', plan()) == sprintf('%J', result), 'legacy AP member changed the native migration plan');
}
const wrong_network = replace(files.network, "option ifname 'eth0.1'", "option ifname 'eth0.1 eth0.2'");
assert(writefile(work + '/uci/network', wrong_network) == length(wrong_network), 'cannot write invalid LAN bridge fixture');
let bridge_rejected = false;
try { plan(); }
catch (e) { bridge_rejected = true; }
assert(bridge_rejected, 'WAN VLAN was accepted as a LAN member');
assert(writefile(work + '/uci/network', files.network) == length(files.network), 'cannot restore bridge fixture');

const openvpn = "config openvpn 'example'\noption enabled '1'\n";
assert(writefile(work + '/uci/openvpn', openvpn) == length(openvpn), 'cannot write stock VPN fixture');
let rejected = false;
try { plan(); }
catch (e) { rejected = true; }
assert(rejected, 'active stock VPN was accepted');
print('Stock 014 Web upgrade UCI conversion passed.\n');
