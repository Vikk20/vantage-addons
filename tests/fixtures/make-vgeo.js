'use strict';
/* Writes a tiny VGEO v1 file (spec 02-geo section 4.2) for the reader's
   tests: documentation ranges mapped to invented records, plus enough
   filler ranges that both families span several index blocks.
     node tests/fixtures/make-vgeo.js [out]   (default tests/fixtures/geo.vgeo) */
const fs = require('fs');
const path = require('path');
const zlib = require('zlib');

function build() {
	const cc = [ 'IN', 'SG', 'DE' ];
	const strings = [];
	const str = s => { const off = strings.reduce((n, x) => n + Buffer.byteLength(x) + 1, 0); strings.push(s); return off; };
	const owners = [ { name: str('example\tExample Owner'), flags: 1 } ];
	const asns = [
		{ asn: 64500, owner: 0, flags: 2, cc: 0, name: str('Example Mobile ISP') },
		{ asn: 64501, owner: 0xffff, flags: 4, cc: 1, name: str('Example Cloud') },
		{ asn: 64502, owner: 0, flags: 0, cc: 2, name: str('Example Net') }
	];
	/* IPv4: filler every /22 from 0.0.0.0 (cc unknown), with the two
	   documentation /24s cut in */
	const v4 = [];
	for (let i = 0; i < 1024; i++) v4.push([ i * 4194304, 255, 0xffffff ]);
	const ip4 = s => s.split('.').reduce((n, o) => n * 256 + +o, 0);
	const cut = (list, start, end, c, a) => {
		const out = [];
		let tail = null;
		for (let k = 0; k < list.length; k++) {
			const r = list[k], next = k + 1 < list.length ? list[k + 1][0] : 2 ** 32;
			if (r[0] < start && next > start) { out.push(r); tail = [ end, r[1], r[2] ]; out.push([ start, c, a ]); if (next > end) out.push(tail); continue; }
			if (r[0] >= start && r[0] < end) { if (next > end) out.push([ end, r[1], r[2] ]); continue; }
			out.push(r);
		}
		return out.sort((x, y) => x[0] - y[0]);
	};
	let l4 = cut(v4, ip4('198.51.100.0'), ip4('198.51.101.0'), 0, 0);
	l4 = cut(l4, ip4('203.0.113.0'), ip4('203.0.114.0'), 1, 1);
	/* IPv6: [ hi32, lo32 ] of the upper 64 bits; filler every 2^22 of hi32,
	   2001:db8::/32 cut in */
	const v6 = [];
	for (let i = 0; i < 1024; i++) v6.push([ i * 4194304, 0, 255, 0xffffff ]);
	const db8 = 0x20010db8;
	const out6 = [];
	for (let k = 0; k < v6.length; k++) {
		const r = v6[k], next = k + 1 < v6.length ? v6[k + 1][0] : 2 ** 32;
		out6.push(r);
		if (r[0] <= db8 && next > db8) { out6.push([ db8, 0, 2, 2 ]); out6.push([ db8 + 1, 0, r[2], r[3] ]); }
	}
	const pool = Buffer.concat(strings.map(s => Buffer.concat([ Buffer.from(s), Buffer.from([ 0 ]) ])));
	const ccB = Buffer.from(cc.join(''), 'ascii');
	const asnB = Buffer.alloc(asns.length * 12);
	asns.forEach((a, i) => { asnB.writeUInt32BE(a.asn, i * 12); asnB.writeUInt16BE(a.owner, i * 12 + 4); asnB.writeUInt8(a.flags, i * 12 + 6); asnB.writeUInt8(a.cc, i * 12 + 7); asnB.writeUInt32BE(a.name, i * 12 + 8); });
	const ownB = Buffer.alloc(owners.length * 8);
	owners.forEach((o, i) => { ownB.writeUInt32BE(o.name, i * 8); ownB.writeUInt16BE(o.flags, i * 8 + 4); });
	const v4B = Buffer.alloc(l4.length * 8);
	l4.forEach((r, i) => { v4B.writeUInt32BE(r[0], i * 8); v4B.writeUInt8(r[1], i * 8 + 4); v4B.writeUIntBE(r[2], i * 8 + 5, 3); });
	const v6B = Buffer.alloc(out6.length * 12);
	out6.forEach((r, i) => { v6B.writeUInt32BE(r[0], i * 12); v6B.writeUInt32BE(r[1], i * 12 + 4); v6B.writeUInt8(r[2], i * 12 + 8); v6B.writeUIntBE(r[3], i * 12 + 9, 3); });
	const parts = [ ccB, asnB, ownB, pool, v4B, v6B ];
	const offs = [];
	let o = 64;
	for (const p of parts) { offs.push(o); o += p.length; }
	const body = Buffer.concat(parts);
	const h = Buffer.alloc(64);
	h.write('VGEO', 0, 'ascii');
	h.writeUInt16BE(1, 4); h.writeUInt16BE(1, 6); h.writeUInt32BE(1796083200, 8);
	h.write('2026-12', 12, 'ascii');
	h.writeUInt32BE(l4.length, 20); h.writeUInt32BE(out6.length, 24); h.writeUInt32BE(asns.length, 28);
	h.writeUInt16BE(cc.length, 32); h.writeUInt16BE(owners.length, 34);
	offs.forEach((x, i) => h.writeUInt32BE(x, 36 + i * 4));
	h.writeUInt32BE(zlib.crc32(body) >>> 0, 60);
	return Buffer.concat([ h, body ]);
}

module.exports = { build };

if (require.main === module) {
	const out = process.argv[2] || path.join(__dirname, 'geo.vgeo');
	fs.writeFileSync(out, build());
	console.log(out);
}
