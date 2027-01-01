'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as wan from 'vantage.addons.wan';
let mod_wan = require('vantage.addons.mod.wan');

const F = 'tests/wan/fixtures/';
let s4 = json(fs.readfile(F + 'wan-status.json'));
let s6 = json(fs.readfile(F + 'wan6-status.json'));
let blob = json(fs.readfile(F + 'wan-blob.json'));

// ---- pure helpers ----------------------------------------------------------
t.eq(wan.valid_iface('wan'), 'wan', 'valid_iface accepts wan');
t.eq(wan.valid_iface('wan_6.1-a'), 'wan_6.1-a', 'valid_iface accepts punctuation');
t.eq(wan.valid_iface('wan;reboot'), null, 'valid_iface rejects shell chars');
t.eq(wan.valid_iface('..'), null, 'valid_iface rejects dot-dot');
t.eq(wan.valid_mode('auto'), 'auto', 'valid_mode auto');
t.eq(wan.valid_mode('bad'), null, 'valid_mode rejects unknown');

t.eq(wan.pick_v4(s4), '203.0.113.2', 'pick_v4 extracts address');
t.eq(wan.pick_v4({ up: false, 'ipv4-address': [ { address: '203.0.113.2' } ] }), null, 'pick_v4 ignores down interface');
t.eq(wan.pick_v6(s6, s4), '2001:db8::2', 'pick_v6 skips link-local and picks global');
t.eq(wan.pick_v6({ up: true, 'ipv6-address': [ { address: 'fe80::1' }, { address: '::1' } ] }, null), null, 'pick_v6 rejects link-local and loopback');
t.eq(wan.pick_v6(null, { up: true, 'ipv6-address': [ { address: '2001:db8::9' } ] }), '2001:db8::9', 'pick_v6 falls back to s4');

t.eq(wan.detect_role('auto', s4, s6), 'router', 'auto with netifd wan -> router');
t.eq(wan.detect_role('auto', null, null), 'ap', 'auto without netifd wan -> ap');
t.eq(wan.detect_role('ap', s4, s6), 'ap', 'explicit ap overrides');

let p = wan.parse_blob(blob);
t.eq([ p.v4, p.v6, p.source, p.at ], [ '203.0.113.2', '2001:db8::2', 'router', 1734456789 ], 'parse_blob unwraps envelope');
t.eq(wan.parse_blob({ v4: '198.51.100.5', v6: 'fe80::1' }), { v4: '198.51.100.5', v6: null, at: null, source: null }, 'parse_blob filters link-local v6');
t.eq(wan.parse_blob({ v: 1, blob: 'other', data: { v4: '203.0.113.2' } }), null, 'parse_blob rejects wrong blob name');

let tile_ok = wan.build_tile({ role: 'ap', v4: '203.0.113.2', v6: '2001:db8::2' }, { enabled: true });
t.eq(tile_ok.v, 1, 'tile v=1');
t.eq(tile_ok.state, 'ok', 'tile state ok');
t.eq(tile_ok.items[0].rows, [ [ '203.0.113.2', 'IPv4' ], [ '2001:db8::2', 'IPv6' ] ], 'tile rows');

let tile_wait = wan.build_tile({ role: 'ap', v4: null, v6: null, sync_enabled: true }, { enabled: true });
t.eq(tile_wait.state, 'off', 'tile waiting state off');
t.eq(tile_wait.items, [], 'tile waiting has empty items');

let tile_off = wan.build_tile({ role: 'router', v4: '203.0.113.2' }, { enabled: false });
t.eq(tile_off.state, 'off', 'tile disabled state off');

// ---- module integration: router mode ---------------------------------------
let configs = {
	vantage_addons: {
		wan: { '.type': 'wan', enabled: '1', mode: 'auto', iface4: 'wan', iface6: 'wan6' }
	}
};
let commits = 0;
function make_uci() {
	return {
		load: () => true,
		get: (c, s, o) => (o == null) ? configs[c]?.[s]?.['.type'] : configs[c]?.[s]?.[o],
		get_all: (c, s) => configs[c]?.[s],
		set: (c, s, o, val) => { configs[c] ??= {}; if (val == null) configs[c][s] = { '.type': o }; else configs[c][s][o] = val; return true; },
		commit: () => { commits++; return true; }
	};
}

let outbox_calls = [], push_calls = [], pulled_cbs = {};
let cur_s4 = s4, cur_s6 = s6, cur_inbox = null, cur_pull_calls = 0, sync_on = true;
let ctx_router = {
	now: () => 1734456800,
	config: (sec) => configs.vantage_addons[sec],
	uci: make_uci,
	viewer: () => null,
	viewing: () => false,
	low_power: () => false,
	ubus: {
		call: (obj, m) => {
			if (obj == 'network.interface.wan' && m == 'status') return cur_s4;
			if (obj == 'network.interface.wan6' && m == 'status') return cur_s6;
			return null;
		}
	},
	uloop: { timer: (ms, cb) => ({ set: () => null, cancel: () => null, cb }) },
	sync: {
		outbox: (b, d) => { push(outbox_calls, [ b, d ]); return true; },
		push_now: (b) => push(push_calls, b),
		inbox: () => cur_inbox,
		on_pulled: (b, cb) => { pulled_cbs[b] = cb; },
		pull_now: () => { cur_pull_calls++; },
		status: () => ({ v: 1, enabled: sync_on, blobs: { wan: { pushed: 1734456800 } } })
	}
};

let inst = mod_wan.init(ctx_router);
let objs = inst.objects;
t.ok(objs['vantage.tile.wan'] && objs['luci.vantage.wan'], 'publishes both ubus objects');
t.eq(length(outbox_calls), 1, 'router pushes initial wan blob');
t.eq(outbox_calls[0][0], 'wan', 'blob name is wan');
t.eq(outbox_calls[0][1].v4, '203.0.113.2', 'blob v4');
t.eq(push_calls, [ 'wan' ], 'push_now called for wan');

let st_r = objs['luci.vantage.wan'].status.call({ args: {} });
t.eq([ st_r.role, st_r.v4, st_r.v6 ], [ 'router', '203.0.113.2', '2001:db8::2' ], 'router status');

// refreshing with unchanged IP does not push again unless forced
objs['luci.vantage.wan'].status.call({ args: {} });
t.eq(length(outbox_calls), 1, 'status read does not re-push');

// the pull of the boot brings back the copy of before it: ours goes again
pulled_cbs.wan();
t.eq(length(outbox_calls), 2, 'written again after the boot pull');
t.eq(push_calls, [ 'wan', 'wan' ], 'and sent');
pop(outbox_calls); pop(push_calls);

// changing WAN IP and calling refresh pushes new blob
cur_s4 = { ...s4, 'ipv4-address': [ { address: '198.51.100.42', mask: 24 } ] };
objs['luci.vantage.wan'].refresh.call({ args: {} });
t.eq(length(outbox_calls), 2, 'refresh pushes new IP');
t.eq(outbox_calls[1][1].v4, '198.51.100.42', 'updated v4 in blob');

// invalid set returns error without committing
t.eq(objs['luci.vantage.wan'].set.call({ args: { enabled: true, mode: 'bogus', iface4: 'wan', iface6: 'wan6' } }), { error: 'invalid' }, 'rejects invalid mode');
t.eq(objs['luci.vantage.wan'].set.call({ args: { enabled: true, mode: 'ap', iface4: 'wan;id', iface6: 'wan6' } }), { error: 'invalid' }, 'rejects shell chars in iface');
t.eq(commits, 0, 'invalid set does not commit');

// ---- switching to AP mode via set ------------------------------------------
let set_res = objs['luci.vantage.wan'].set.call({ args: { enabled: true, mode: 'ap', iface4: 'wan', iface6: 'wan6' } });
t.eq([ set_res.ok, set_res.role, commits ], [ true, 'ap', 1 ], 'set switches to ap and commits');
t.eq(cur_pull_calls, 1, 'set in ap mode triggers pull_now');

// simulate sync delivering wan blob
cur_inbox = blob;
pulled_cbs.wan();
let tile_ap = objs['vantage.tile.wan'].status.call({ args: {} });
t.eq(tile_ap.state, 'ok', 'ap tile ok after pull');
t.eq(tile_ap.note, 'From router via sync', 'ap tile note');
t.eq(tile_ap.items[0].rows, [ [ '203.0.113.2', 'IPv4' ], [ '2001:db8::2', 'IPv6' ] ], 'ap tile shows router WAN');

t.done();
