'use strict';
/* Pins, per package (spec 00-overview section 8): its ACL groups and
   methods; every rpc.declare of its pages granted by one of its groups
   (or named below as granted elsewhere) and every grant used; the menu's
   ACL dependencies; the programs its router-side code may start; the
   paths it writes; the uci configs it commits. A change to any of these
   means changing this file with it and saying why in the commit. */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { ROOT, packages, walk } = require('./helpers');

const POLICY = {
	'vantage-addons-common': {
		acl: {
			'luci-app-vantage-addons': { read: { 'luci.vantage.addons': [ 'device' ], 'vantage.tile.*': [ 'status' ] } },
			'luci-app-vantage-addons-sync': {
				read: { 'luci.vantage.sync': [ 'status' ] },
				write: { 'luci.vantage.sync': [ 'sync_setup', 'sync_key', 'replace_key', 'sync_probe', 'sync_trust', 'sync_test', 'sync_now', 'pull_now', 'set' ] }
			}
		},
		/* calls granted by someone else: LuCI's own session read */
		external: [ 'session access' ],
		/* grants this package's pages do not call: read by other add-ons'
		   pages through their own groups */
		unused: [],
		programs: [
			'/bin/gzip', '/bin/kill', '/bin/sh', '/etc/init.d/', '/sbin/logread', '/usr/bin/apk', '/usr/bin/dbclient',
			'/usr/bin/dropbearkey', '/usr/bin/logger', '/usr/bin/sha256sum', '/usr/libexec/vantage-addons/sync-ssh', '/usr/sbin/conntrack'
		],
		writes: [ '/etc/vantage-addons', '/etc/vantage-overlay', '/var/run/vantage-netd', '/var/run/vantage-sync' ],
		commits: [ 'CONFIG' ]
	},
	'luci-app-vantage-actions': {
		acl: {
			'luci-app-vantage-actions-block': {
				read: { 'luci.vantage.actions': [ 'caps', 'blocked' ], 'luci.vantage.addons': [ 'devices' ] },
				write: { 'luci.vantage.actions': [ 'block', 'unblock', 'reapply' ] }
			},
			'luci-app-vantage-actions-capture': {
				read: { 'luci.vantage.actions': [ 'caps', 'capture_status' ] },
				write: { 'luci.vantage.actions': [ 'capture_start', 'capture_stop', 'capture_discard' ] }
			},
			'luci-app-vantage-actions-rename': {
				read: { 'luci.vantage.actions': [ 'caps', 'dhcp_name_get' ] },
				write: { 'luci.vantage.actions': [ 'dhcp_name_set', 'dhcp_name_clear' ] }
			}
		},
		allowFile: [ 'luci-app-vantage-actions-capture' ],
		menuAcl: [ 'luci-app-vantage-actions-block' ],
		external: [ 'luci.vantage set_alias' ],
		unused: [],
		programs: [
			'/bin/kill', '/bin/sh', '/etc/init.d/dnsmasq', '/etc/init.d/vantage-block',
			'/sbin/start-stop-daemon', '/usr/libexec/vantage-actions/block-apply',
			'/usr/libexec/vantage-actions/capture', '/usr/bin/tcpdump', '/usr/sbin/conntrack',
			'/usr/sbin/nft', '/usr/sbin/tcpdump'
		],
		writes: [ '/etc/vantage', '/var/run/vantage-capture' ],
		commits: [ 'CONFIG', 'DHCP_CONFIG' ]
	},
	'luci-app-vantage-flows': {
		acl: {
			'luci-app-vantage-flows': {
				read: {
					'luci.vantage.flows': [ 'status', 'devices', 'device', 'live', 'lookups' ]
				}
			},
			'luci-app-vantage-flows-admin': {
				write: {
					'luci.vantage.flows': [ 'set_dns', 'test_dns', 'set_dnsmasq_log' ]
				}
			}
		},
		/* the device rates (devrates.js): the dashboard's own groups
		   (luci-app-vantage, luci-app-vantage-aps-view), read-only, asked
		   only where the login's ACL grants them */
		external: [ 'session access', 'luci.vantage wireless', 'iwinfo assoclist', 'vantage.collector report',
			'luci.vantage wired', 'luci.vantage.ports counters', 'network.device status' ],
		unused: [],
		programs: [ '/etc/init.d/dnsmasq', '/sbin/logread' ],
		writes: [ '/etc/vantage-addons', '/var/run/vantage-geo' ],
		commits: [ "'dhcp'", 'CONFIG' ]
	},
	'luci-app-vantage-geo': {
		acl: {
			'luci-app-vantage-geo': {
				read: {
					'luci.vantage.geo': [ 'status', 'summary', 'destinations', 'device' ],
					'luci.vantage.sync': [ 'status' ]
				}
			},
			'luci-app-vantage-geo-admin': {
				write: {
					'luci.vantage.geo': [ 'set_home', 'db_fetch' ]
				}
			}
		},
		external: [],
		unused: [],
		programs: [ '/bin/gzip', '/bin/sh' ],
		writes: [ '/var/run/vantage-geo' ],
		commits: [ 'CONFIG' ]
	},
	'luci-app-vantage-linkpool': {
		acl: {
			/* asked by the dashboard itself (its uplink providers) */
			'vantage-uplink-lpool': { read: { 'vantage.uplink.lpool': [ 'status' ] } }
		},
		menuAcl: [ 'linkpool' ],
		external: [ 'linkpool status', 'linkpool set', 'luci-rpc getHostHints', 'luci.vantage.flows device' ],
		unused: [ 'vantage.uplink.lpool status' ],
		programs: [],
		writes: [],
		commits: []
	},
	'luci-app-vantage-perf': {
		acl: {
			'luci-app-vantage-perf': {
				read: {
					'luci.vantage.perf': [ 'status', 'now', 'history', 'programs', 'boots' ],
					'luci.vantage.addons': [ 'services' ],
					'luci.vantage.sync': [ 'status' ]
				}
			},
			'luci-app-vantage-perf-admin': {
				write: {
					'luci.vantage.addons': [ 'service' ]
				}
			}
		},
		external: [ 'session access', 'luci.vantage crash' ],
		unused: [],
		programs: [],
		writes: [ '/var/run/vantage-perf', '/var/run/vantage-sync' ],
		commits: []
	},
	'luci-app-vantage-roam': {
		acl: {
			'luci-app-vantage-roam': {
				read: {
					'luci.vantage.roam': [ 'status', 'summary', 'events', 'device' ],
					'luci.vantage.sync': [ 'status' ]
				}
			},
			'luci-app-vantage-roam-admin': {
				write: {
					'luci.vantage.roam': [ 'pair_code', 'pair_add', 'pair_finish', 'pair_remove' ]
				}
			}
		},
		external: [ 'session access' ],
		unused: [],
		programs: [
			'/bin/kill', '/bin/sh', '/sbin/logread', '/usr/bin/dbclient',
			'/usr/bin/dropbearkey', '/usr/libexec/vantage-addons/roam-down',
			'/usr/libexec/vantage-addons/roam-ingest'
		],
		writes: [ '/etc/dropbear', '/etc/vantage-addons', '/var/run/vantage-roam' ],
		commits: []
	},
	'luci-app-vantage-sqm': {
		acl: {
			'luci-app-vantage-sqm': {
				read: {
					'luci.vantage.sqm': [ 'status', 'now', 'history', 'tests' ],
					'luci.vantage.sync': [ 'status' ]
				}
			},
			'luci-app-vantage-sqm-admin': {
				read: { 'luci.vantage.sqm': [ 'test_status' ] },
				write: { 'luci.vantage.sqm': [ 'test_start', 'set_test' ] }
			},
			'vantage-tile-sqm': {
				read: { 'vantage.tile.sqm': [ 'status' ] }
			}
		},
		external: [],
		unused: [ 'vantage.tile.sqm status' ],
		programs: [
			'/bin/kill', '/bin/ping', '/bin/sh', '/bin/uclient-fetch',
			'/sbin/start-stop-daemon', '/sbin/tc', '/usr/bin/curl',
			'/usr/libexec/vantage-addons/sqm-test', '/usr/sbin/tc'
		],
		writes: [ '/var/run/vantage-sqm', '/var/run/vantage-sync' ],
		commits: [ 'CONFIG' ]
	},
	'luci-app-vantage-vpn': {
		acl: {
			'luci-app-vantage-vpn': {
				read: {
					'luci.vantage.vpn': [ 'wg_get', 'wg_hosts', 'ts_get' ]
				}
			},
			'luci-app-vantage-vpn-admin': {
				write: {
					'luci.vantage.vpn': [ 'wg_up', 'wg_down', 'wg_set', 'ts_up', 'ts_down', 'ts_set' ]
				}
			}
		},
		external: [],
		unused: [],
		programs: [ '/etc/init.d/pbr', '/usr/bin/wg' ],
		writes: [ '/var/run/tailscale', '/var/run/vantage-geo' ],
		commits: [ "'pbr'" ]
	},
	'luci-app-vantage-wan': {
		acl: {
			'luci-app-vantage-wan': {
				read: {
					'luci.vantage.wan': [ 'status' ],
					'luci.vantage.sync': [ 'status' ]
				}
			},
			'luci-app-vantage-wan-admin': {
				write: {
					'luci.vantage.wan': [ 'set', 'refresh' ]
				}
			},
			'vantage-tile-wan': {
				read: {
					'vantage.tile.wan': [ 'status' ]
				}
			}
		},
		external: [ 'session access' ],
		unused: [ 'vantage.tile.wan status' ],
		programs: [],
		writes: [],
		commits: [ 'CONFIG' ]
	},
	'vantage-addons-icons': {
		acl: {},
		external: [],
		unused: [],
		programs: [],
		writes: [],
		commits: []
	},
	'luci-app-vantage-wifi': {
		acl: {
			'luci-app-vantage-wifi': {
				read: {
					'luci.vantage.wifi': [ 'status', 'radios', 'stations', 'station', 'channels', 'rooms', 'walk_status' ]
				}
			},
			'luci-app-vantage-wifi-walk': {
				write: {
					'luci.vantage.wifi': [ 'room_add', 'room_rename', 'room_delete', 'result_delete', 'walk_start', 'walk_cancel' ]
				}
			},
			'luci-app-vantage-wifi-admin': {
				write: {
					'luci.vantage.wifi': [ 'scan' ]
				}
			}
		},
		external: [],
		unused: [],
		programs: [],
		writes: [ '/var/run/vantage-wifi' ],
		commits: []
	}
};

function files(pkg, re) {
	const dir = path.join(ROOT, pkg);
	return walk(dir).filter(f => re.test(f)).map(f => path.join(dir, f));
}

function acls(pkg, allowFile) {
	const out = {};
	for (const f of files(pkg, /^root\/usr\/share\/rpcd\/acl\.d\/.*\.json$/)) {
		const j = JSON.parse(fs.readFileSync(f, 'utf8'));
		for (const g in j) {
			out[g] = {};
			for (const kind of [ 'read', 'write' ]) {
				if (!j[g][kind]) continue;
				const k = Object.keys(j[g][kind]);
				const extra = allowFile && allowFile.includes(g) && kind === 'read' ? [ 'file', 'cgi-io' ] : [];
				assert.deepStrictEqual(k.filter(x => x !== 'ubus' && !extra.includes(x)), [], `${g} ${kind}: only ubus grants (no file, uci or cgi-io)`);
				out[g][kind] = j[g][kind].ubus;
			}
			assert.ok(typeof j[g].description === 'string' && j[g].description.length > 10, `${g}: a description`);
		}
	}
	return out;
}

function declares(pkg) {
	const out = new Set();
	for (const f of files(pkg, /^htdocs\/.*\.js$/)) {
		const src = fs.readFileSync(f, 'utf8');
		for (const m of src.matchAll(/rpc\.declare\(\{\s*object:\s*'([^']+)',\s*method:\s*'([^']+)'/g)) out.add(m[1] + ' ' + m[2]);
		assert.ok(!/rpc\.declare\(\{\s*object:\s*[^'\s]/.test(src), `${f}: object names are literals`);
	}
	return out;
}

/* ucode and shell files that run on the router */
function routerCode(pkg) {
	return files(pkg, /^root\//).filter(f => {
		const head = fs.readFileSync(f, 'utf8').slice(0, 64);
		return /\.uc$/.test(f) || /^#!.*(ucode|\/sh|rc\.common)/.test(head);
	});
}

for (const pkg of packages()) {
	test(`policy: ${pkg} has a pinned policy`, () => {
		assert.ok(POLICY[pkg], `add ${pkg} to POLICY in tests/acl-policy.test.js`);
	});
	const pol = POLICY[pkg];
	if (!pol) continue;

	test(`policy: ${pkg} ACL groups`, () => {
		assert.deepStrictEqual(acls(pkg, pol.allowFile), pol.acl);
	});

	test(`policy: ${pkg} every call granted, every grant used`, () => {
		const granted = new Set();
		for (const g of Object.values(acls(pkg, pol.allowFile)))
			for (const kind of [ 'read', 'write' ])
				for (const [ o, ms ] of Object.entries(g[kind] || {}))
					for (const m of ms) granted.add(o + ' ' + m);
		const used = declares(pkg);
		/* an object wildcard (rpcd matches it as a glob) grants its method
		   on every object it matches */
		const globs = [ ...granted ].filter((c) => c.includes('*')).map((c) => {
			const [ o, m ] = c.split(' ');
			return { re: new RegExp('^' + o.replace(/[.]/g, '\\.').replace(/\*/g, '[^ ]*') + '$'), m, c };
		});
		const byGlob = (c) => { const [ o, m ] = c.split(' '); return globs.find((g) => g.m === m && g.re.test(o)); };
		for (const c of used)
			assert.ok(granted.has(c) || byGlob(c) || pol.external.includes(c), `${c} is called but not granted`);
		for (const c of granted)
			assert.ok(used.has(c) || [ ...used ].some((u) => byGlob(u) && byGlob(u).c === c) || pol.unused.includes(c), `${c} is granted but no page calls it`);
	});

	test(`policy: ${pkg} menu depends on its own groups`, () => {
		const groups = Object.keys(acls(pkg, pol.allowFile));
		for (const f of files(pkg, /^root\/usr\/share\/luci\/menu\.d\/.*\.json$/)) {
			const j = JSON.parse(fs.readFileSync(f, 'utf8'));
			for (const [ node, e ] of Object.entries(j)) {
				const dep = e.depends && e.depends.acl;
				assert.ok(Array.isArray(dep) && dep.length, `${node}: depends on an ACL group`);
				for (const g of dep) assert.ok(groups.includes(g) || (pol.menuAcl && pol.menuAcl.includes(g)), `${node}: ${g} is not a group of ${pkg}`);
			}
		}
	});

	test(`policy: ${pkg} programs started`, () => {
		const found = new Set();
		for (const f of routerCode(pkg)) {
			const src = fs.readFileSync(f, 'utf8');
			for (const m of src.matchAll(/'(\/(?:usr\/)?s?bin\/[\w.-]+|\/usr\/libexec\/[\w./-]+|\/etc\/init\.d\/[\w.-]*)'/g)) found.add(m[1]);
			/* a command line put together from data goes nowhere near a shell */
			assert.ok(!/system\(\s*['"`]/.test(src.replace(/^\s*\/\/.*$/gm, '')), `${f}: system() takes an argument vector`);
		}
		assert.deepStrictEqual([ ...found ].sort(), pol.programs.slice().sort());
	});

	test(`policy: ${pkg} writes only its own paths`, () => {
		const found = new Set();
		for (const f of routerCode(pkg)) {
			const src = fs.readFileSync(f, 'utf8');
			for (const m of src.matchAll(/'(\/(?:var\/run|tmp|etc|overlay)\/[\w.-]+)/g)) {
				const p = m[1];
				/* read-only sources */
				if ([ '/etc/init.d', '/tmp/dhcp.leases', '/etc/config' ].includes(p) || p.startsWith('/etc/init.d/')) continue;
				found.add(p);
			}
			assert.ok(!/\/overlay\//.test(src), `${f}: never the overlay`);
		}
		assert.deepStrictEqual([ ...found ].sort(), pol.writes.slice().sort());
		const commits = new Set();
		for (const f of routerCode(pkg))
			for (const m of fs.readFileSync(f, 'utf8').matchAll(/\.commit\(\s*([^)]*)\)/g)) commits.add(m[1].trim());
		assert.deepStrictEqual([ ...commits ].sort(), pol.commits.slice().sort());
	});
}
