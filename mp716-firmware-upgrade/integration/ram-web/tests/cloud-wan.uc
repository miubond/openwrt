'use strict';
import { recovery_resolvers } from '/usr/share/mp716/cloud-wan.uc';

const resolv = '# Interface mp716wgc\nnameserver 1.1.1.1\nnameserver 10.66.66.1\n' +
	'nameserver fd01::1\nnameserver 2606:4700:4700::1111\n' +
	'# Interface wan\nnameserver 192.168.0.1\nnameserver 192.168.0.1\n' +
	'# Interface lan\nnameserver 192.168.199.1\n';
assert(join(',', recovery_resolvers(resolv, false)) == '1.1.1.1,2606:4700:4700::1111,192.168.0.1',
	'recovery accepts public tunnel resolvers and the WAN resolver');
assert(join(',', recovery_resolvers(resolv, true)) == '192.168.0.1',
	'healthy tunnel DNS remains on the tunnel');
assert(!length(recovery_resolvers('nameserver 8.8.8.8\n', false)), 'unknown interfaces stay unchanged');
print('cloud WAN recovery resolver tests passed\n');
