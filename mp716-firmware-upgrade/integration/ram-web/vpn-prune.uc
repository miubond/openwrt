'use strict';
import { cursor } from 'uci';
import { prune_retired_vpn, saved_openvpn_enabled } from '/usr/share/mp716/vpn-retired.uc';

let c=cursor(), keep=saved_openvpn_enabled(c);
for(let pkg in ['network','firewall'])prune_retired_vpn(c,pkg,keep);
