// Pure parser/calibration regressions: no device commands or configuration writes.
import { parse_switch_link, mapping_labels, physical_ports, all_lan_links_down } from '../physical-ports.uc';
let passed=[];
function assert(ok,name){if(!ok)die(name);push(passed,name);}
function cmd(text,code){return {output:text,code:code ?? 0};}
let down=parse_switch_link(3,cmd('port:3 link:down\n'));
assert(down.linkKnown && down.linkUp==false,'known_down');
let up=parse_switch_link(3,cmd('port:3 link:up speed:100baseT full-duplex \n'));
let up_trim=parse_switch_link(4,cmd('port:4 link:up speed:100baseT full-duplex \n'));
assert(up_trim.linkKnown && up_trim.linkUp && up_trim.speedMbps==100,'known_up_speed_trailing_space');
assert(up.linkKnown && up.linkUp && up.speedMbps==100,'known_up_speed');
for(let bad in [cmd('',1),cmd('port:3 link:down',255),cmd('garbage'),cmd('port:2 link:down'),cmd('port:3 link:down\nport:3 link:up'),cmd('port:3 link:up speed:999baseT full-duplex'),cmd('port:3 link:up'),null]) {
	let row=parse_switch_link(3,bad);assert(row.linkUp==null && !row.linkKnown,'query_failure_or_unknown_never_down_'+length(passed));
}
let mac='00:1c:a3:36:43:55', board='yunxm,mp716';
let map={schema:'mp716-port-map/v1',board:board,device_mac:mac,switch:'switch0',mappings:[{switch_port:3,label:'LAN4',verified:true,evidence:['aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa','bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb']}]};
assert(mapping_labels(sprintf('%J',map),board,mac)[3]=='LAN4','same_device_partial_map');
assert(!length(keys(mapping_labels(sprintf('%J',map),board,'00:1c:a3:36:43:56'))),'other_device_rejected');
assert(!length(keys(mapping_labels(sprintf('%J',map),'other-board',mac))),'other_board_rejected');
for(let row in [{...map.mappings[0],verified:false},{...map.mappings[0],evidence:[]},{...map.mappings[0],switch_port:6},{...map.mappings[0],label:'LAN5'}]) {
	assert(!length(keys(mapping_labels(sprintf('%J',{...map,mappings:[row]}),board,mac))),'invalid_calibration_rejected_'+length(passed));
}
assert(!length(keys(mapping_labels(sprintf('%J',{...map,mappings:[map.mappings[0],{...map.mappings[0],switch_port:2}]}),board,mac))),'duplicate_labels_rejected');
assert(!length(keys(mapping_labels(sprintf('%J',{...map,mappings:[{...map.mappings[0],evidence:[map.mappings[0].evidence[0],map.mappings[0].evidence[0]]}]}),board,mac))),'duplicate_evidence_is_not_two_samples');
let calls=0, ports=physical_ports((command)=>{calls++;return cmd('unavailable',1);},{'3':'LAN4'});
assert(calls==2 && length(ports)==5 && ports[3].label=='LAN4' && ports[3].mappingVerified,'verified_label_independent_of_live_link');
assert(ports[4].role=='unknown' && ports[4].label=='P4' && !ports[4].mappingVerified,'p4_not_guessed_wan');
assert(ports[3].linkUp==null && !ports[3].linkKnown,'mapped_port_query_failure_unknown');
let known = physical_ports(() => cmd('port:0 link:up speed:100baseT full-duplex\nport:1 link:down\nport:2 link:down\nport:3 link:down\nport:4 link:up speed:100baseT full-duplex'),
	{'0':'LAN1', '1':'LAN2', '2':'LAN3', '3':'LAN4', '4':'WAN'});
let only_wan = physical_ports(() => cmd('port:0 link:down\nport:1 link:down\nport:2 link:down\nport:3 link:down\nport:4 link:up speed:100baseT full-duplex'),
	{'0':'LAN1', '1':'LAN2', '2':'LAN3', '3':'LAN4', '4':'WAN'});
assert(all_lan_links_down(only_wan), 'wired_neighbors_excluded_when_only_wan_is_up');
assert(!all_lan_links_down(known), 'connected_lan_preserves_wired_neighbors');
assert(!all_lan_links_down(ports), 'unknown_or_unverified_port_is_not_disconnected');
assert(!all_lan_links_down(slice(only_wan, 0, 3)), 'incomplete_lan_snapshot_is_not_disconnected');
let ordered_labels=[];
for (let port in known) push(ordered_labels,port.label);
assert(join(',', ordered_labels) == 'LAN4,LAN3,LAN2,LAN1,WAN', 'verified_ports_follow_chassis_order');
assert(known[0].id == 'port3' && known[0].linkUp == false && known[3].id == 'port0' && known[3].linkUp == true,
	'chassis_sort_preserves_switch_link_association');
printf('%J\n',{passed:passed,pure_parser_only:true,device_commands_executed:0});
