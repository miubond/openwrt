'use strict';

// Remove only the derived UCI sections owned by the old MP716 VPN controller.
// The saved client profiles, Wi-Fi, upstream PPPoE and WireGuard stay intact.
export function prune_retired_vpn(c, pkg, openvpn_enabled) {
	let remove=[], zone=null;
	c.foreach(pkg,null,(row)=>{
		let name=row['.name'];
		if(row.mp716_managed!='1')return;
		if(pkg=='network') {
			if(match(name,/^(mp716pptp|mp716l2tp|mp716_vpn_(pptp|l2tp|route_[0-9]+))$/))push(remove,name);
		} else if(pkg=='firewall') {
			if(match(name,/^mp716_vpn_(pptp|gre|l2tp|ike|esp)$/))push(remove,name);
			if(match(name,/^mp716_vpn_(zone|fwd_(lan_mp716_vpn|mp716_vpn_lan|mp716_vpn_wan))$/)) {
				if(!openvpn_enabled)push(remove,name);
				else if(name=='mp716_vpn_zone')zone=row;
			}
		}
	});
	for(let name in remove)if(!c.delete(pkg,name))die('无法清理旧 VPN 配置');
	let changed=length(remove)>0;
	if(zone) {
		let name=zone['.name'];
		if(zone.network!=null) {
			if(!c.delete(pkg,name,'network'))die('无法更新 OpenVPN 防火墙区域');
			changed=true;
		}
		let devices=type(zone.device)=='array'?zone.device:[zone.device];
		if(length(devices)!=1 || devices[0]!='tun-mp716') {
			if(!c.set(pkg,name,'device',['tun-mp716']))die('无法更新 OpenVPN 防火墙接口');
			changed=true;
		}
	}
	if(changed && !c.commit(pkg))die('无法保存已迁移的 VPN 网络配置');
	return changed;
};

export function saved_openvpn_enabled(c) {
	let raw=c.get('mp716_vpn','openvpn','data');
	try {return !!raw && json(raw)?.enabled==true;} catch(e) {return false;}
};
