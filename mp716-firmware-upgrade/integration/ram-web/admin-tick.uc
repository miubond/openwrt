'use strict';
import { tick } from '/usr/share/mp716/admin-state.uc';
import { tick_system } from '/usr/share/mp716/system-admin.uc';
import { connect } from 'ubus';
import { stat } from 'fs';
import { warm_api_cache } from '/usr/share/mp716/admin.uc';
import { firmware_job_busy, firmware_job_tick } from '/usr/share/mp716/firmware-job.uc';
import { wg_reconnect_tick } from '/usr/share/mp716/wg-reconnect.uc';
import { recovery_supervisor_tick } from '/usr/share/mp716/recovery-supervisor.uc';

// 首页仍在轮询且无升级任务时，才预采集下一次首页快照。
const UI_ACTIVE_MARK = '/tmp/mp716-ui-active';
const UI_ACTIVE_SEC = 30;

function should_warm() {
	let mark = stat(UI_ACTIVE_MARK);
	return mark && time() - mark.mtime <= UI_ACTIVE_SEC && !firmware_job_busy();
}

tick();
tick_system();
firmware_job_tick();
try { recovery_supervisor_tick(); } catch (e) {}
try { wg_reconnect_tick(); } catch (e) {}
try {
	if (should_warm()) {
		let bus = connect();
		if (bus != null) warm_api_cache(bus);
	}
} catch (e) {
}
