'use strict';
import { read_models, openvpn_plan } from '/usr/share/mp716/vpn-runtime.uc';
import { route_vpn } from '/usr/share/mp716/vpn.uc';
import { prune_retired_vpn, saved_openvpn_enabled } from '/usr/share/mp716/vpn-retired.uc';

let owner='00000000000000000000000000000000';
for(let path in ['pptp','pptpd','xl2tp','xl2tpd','users','online','online/disconnect'])
	for(let method in ['GET','POST'])
		if(route_vpn(null,method,'vpn/'+path,{},owner)?.error!='NOT_IMPLEMENTED')die(path);

let source={get:(pkg,name,option)=>{
	if(pkg!='mp716_vpn' || name!='openvpn' || option!='data')die('retired credentials read');
	return '{"enabled":true,"host":"vpn.example.com"}';
}};
let m=read_models(source), files=openvpn_plan(m,()=> 'test CA');
if(!saved_openvpn_enabled(source) || m.pptpd.enabled || m.xl2tp.enabled || !m.openvpn.enabled ||
   length(keys(files))!=3 || !json(files['services.json']).openvpn ||
   index(files['openvpn.conf'],'remote vpn.example.com 1194')<0)die('OpenVPN-only service plan');

let rows={network:{},firewall:{}}, commits=[];
function add(pkg,name,owned) {
	rows[pkg][name]={'.name':name,mp716_managed:owned?'1':'0'};
}
let c={
	foreach:(pkg,kind,fn)=>{for(let n,row in rows[pkg])fn(row);},
	delete:(pkg,n,opt)=>{if(opt)delete rows[pkg][n][opt];else delete rows[pkg][n];return true;},
	set:(pkg,n,opt,v)=>{rows[pkg][n][opt]=v;return true;},
	commit:(pkg)=>{push(commits,pkg);return true;}
};
for(let n in ['mp716pptp','mp716l2tp','mp716_vpn_route_0','mp716_vpn_wgc_peer'])add('network',n,true);
add('network','wan',false);
for(let n in ['mp716_vpn_gre','mp716_vpn_l2tp','mp716_vpn_ike','mp716_vpn_esp',
              'mp716_vpn_zone','mp716_vpn_fwd_lan_mp716_vpn','mp716_vpn_wgc_zone'])add('firewall',n,true);
add('firewall','mp716_vpn_pptp',false);
rows.firewall.mp716_vpn_zone.network=['mp716pptp'];
rows.firewall.mp716_vpn_zone.device=['ppp+','tun-mp716','!pppoe+'];
for(let pkg in ['network','firewall'])if(!prune_retired_vpn(c,pkg,true) || prune_retired_vpn(c,pkg,true))die('idempotency');
if(length(keys(rows.network))!=2 || !rows.network.wan || !rows.network.mp716_vpn_wgc_peer ||
   length(keys(rows.firewall))!=4 || !rows.firewall.mp716_vpn_wgc_zone || !rows.firewall.mp716_vpn_pptp ||
   !rows.firewall.mp716_vpn_fwd_lan_mp716_vpn || rows.firewall.mp716_vpn_zone.network!=null ||
   join(',',rows.firewall.mp716_vpn_zone.device)!='tun-mp716')die('VPN ownership boundaries');
if(!prune_retired_vpn(c,'firewall',false) || length(keys(rows.firewall))!=2 || length(commits)!=3)
	die('disabled OpenVPN zone retained');
printf('VPN product profile, legacy restore and OpenVPN plan passed\n');
