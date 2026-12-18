'use strict';
import * as t from 't';
import * as fs from 'fs';
import * as id from 'vantage.addons.identity';

const T = getenv('VX_TMP');
const OUI = T + '/oui.bin';

let rc = system([ 'python3', '-I', 'tools/oui-build', '--csv', 'tests/fixtures/oui.csv', '--out', OUI, '-q' ]);
t.eq(rc, 0, 'oui-build builds fixture binary');

let o = id.oui_open(OUI);
t.ok(!o.error, 'oui_open succeeds');
t.eq(o.n_mal, 28, 'MA-L count');
t.eq(o.n_mam, 1, 'MA-M count');
t.eq(o.n_mas, 1, 'MA-S count');

// MA-S, MA-M, MA-L lookups (longest prefix wins)
t.eq(id.oui_lookup(o, '00:00:5e:00:53:01'), 'Example Micro', 'MA-S overrides MA-L');
t.eq(id.oui_lookup(o, '04:00:5e:00:53:02'), 'Wren Wireless', 'MA-M lookup (IEEE RA in MA-L skipped)');
t.eq(id.oui_lookup(o, '08:00:5e:00:53:03'), 'Acme Networks', 'MA-L normalised ALL-CAPS and suffix');
t.eq(id.oui_lookup(o, '08-00-5E-00-53-03'), 'Acme Networks', 'dash uppercase MAC');
t.eq(id.oui_lookup(o, '08005e005303'), 'Acme Networks', 'bare hex MAC');

// Lookup edge cases: misses, boundary prefixes, invalid inputs
t.eq(id.oui_lookup(o, '0c:00:5e:00:53:04'), null, 'unknown OUI returns null');
t.eq(id.oui_lookup(o, '00:00:00:00:00:00'), null, 'before first entry');
t.eq(id.oui_lookup(o, 'ff:ff:ff:ff:ff:ff'), null, 'multicast/broadcast skipped');
t.eq(id.oui_lookup(o, 'not-a-mac'), null, 'invalid MAC returns null');

// Locally administered / randomised MACs (bit 0x02) are skipped even if in table
t.eq(id.oui_lookup(o, '02:00:5e:00:53:01'), null, 'bit 0x02 skipped (02:...)');
t.eq(id.oui_lookup(o, '06:00:5e:00:53:01'), null, 'bit 0x02 skipped (06:...)');
t.eq(id.oui_lookup(o, '0a:00:5e:00:53:01'), null, 'bit 0x02 skipped (0a:...)');
t.eq(id.oui_lookup(o, '0e:00:5e:00:53:01'), null, 'bit 0x02 skipped (0e:...)');
t.eq(id.oui_lookup(o, '01:00:5e:90:10:01'), null, 'multicast bit 0x01 skipped');

id.oui_close(o);
t.eq(id.oui_lookup(o, '08:00:5e:00:53:03'), null, 'lookup after close returns null');

// Open error cases
t.eq(id.oui_open(T + '/missing.bin').error, 'missing', 'missing file');
t.eq(id.oui_open('tests/fixtures/dhcp.leases').error, 'bad', 'bad magic');
fs.writefile(T + '/trunc.bin', 'VOUI\x00\x01\x00\x00');
t.eq(id.oui_open(T + '/trunc.bin').error, 'bad', 'truncated file');

// Full identity integration with oui path and fallback
let tb = id.create({ oui: OUI });
id.update(tb, {
	neigh: [
		{ mac: '00:00:5e:00:53:01', ip: '192.0.2.10', v6: false, net: 'lan' },
		{ mac: '04:00:5e:00:53:02', ip: '192.0.2.11', v6: false, net: 'lan' },
		{ mac: '08:00:5e:00:53:03', ip: '192.0.2.12', v6: false, net: 'lan' },
		{ mac: '0c:00:5e:00:53:04', ip: '192.0.2.13', v6: false, net: 'lan' },
		{ mac: '02:00:5e:00:53:05', ip: '192.0.2.14', v6: false, net: 'lan' },
		{ mac: '06:00:5e:00:53:06', ip: '192.0.2.15', v6: false, net: 'lan' }
	],
	aliases: [ { mac: '00:00:5e:00:53:01', name: 'TV' } ]
}, 1000);

t.eq(id.name(tb, '00:00:5e:00:53:01'), [ 'TV', 'alias' ], 'alias overrides OUI vendor');
t.eq(id.name(tb, '04:00:5e:00:53:02'), [ 'Wren Wireless 53:02', 'vendor' ], 'MA-M vendor name');
t.eq(id.name(tb, '08:00:5e:00:53:03'), [ 'Acme Networks 53:03', 'vendor' ], 'MA-L vendor name');
t.eq(id.name(tb, '0c:00:5e:00:53:04'), [ 'Device 53:04', 'vendor' ], 'unknown OUI falls back to Device xx:yy');
t.eq(id.name(tb, '02:00:5e:00:53:05'), [ 'Private address 53:05', 'private' ], 'local MAC 02:... gets Private address');
t.eq(id.name(tb, '06:00:5e:00:53:06'), [ 'Private address 53:06', 'private' ], 'local MAC 06:... gets Private address');
id.close(tb);

// Missing OUI table falls back gracefully to Device xx:yy
let tb2 = id.create({ oui: T + '/nope.bin' });
id.update(tb2, {
	neigh: [ { mac: '08:00:5e:00:53:03', ip: '192.0.2.20', v6: false, net: 'lan' } ]
}, 1000);
t.eq(id.name(tb2, '08:00:5e:00:53:03'), [ 'Device 53:03', 'vendor' ], 'missing OUI table falls back to Device xx:yy');
id.close(tb2);

t.done();
