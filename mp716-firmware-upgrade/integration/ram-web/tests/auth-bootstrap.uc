'use strict';
import { root_password_unset, setup_lan_client, setup_password_valid } from '/usr/share/mp716/auth-bootstrap.uc';

assert(root_password_unset('root:::0:99999:7:::\n'), 'factory root not detected');
assert(!root_password_unset('root:locked:0:0:99999:7:::\n'), 'configured root can be overwritten');
assert(!root_password_unset('admin:::0:99999:7:::\n'), 'missing root accepted');
let lan = { up: true, 'ipv4-address': [{ address: '192.168.1.1', mask: 24 }] };
assert(setup_lan_client(lan, '192.168.1.1', '192.168.1.2'), 'factory LAN denied');
assert(!setup_lan_client(lan, '10.251.0.140', '10.251.0.124'), 'WAN allowed');
assert(!setup_lan_client(lan, '192.168.1.1', '192.168.2.2'), 'routed client allowed');
assert(!setup_lan_client(lan, '192.168.1.1', '192.168.1.255'), 'broadcast accepted');
assert(!setup_lan_client({ ...lan, up: false }, '192.168.1.1', '192.168.1.2'), 'down LAN approved');
assert(setup_password_valid('safePassword-fixture'), 'valid password denied');
assert(!setup_password_valid('short'), 'short password accepted');
assert(!setup_password_valid('Password\nInjected'), 'line break accepted');
print('factory password setup guards passed\n');
