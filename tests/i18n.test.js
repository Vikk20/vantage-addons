'use strict';
/* translation templates match the sources; the shared modules carry no
   words of their own (callers pass translated strings in) */
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');
const { run, scanCode } = require('../dev/i18n/update');
const { ROOT } = require('./helpers');

test('extraction', () => {
	const got = [];
	scanCode("_('a %s').format(x); _('In', 'vantage'); N_(n, '%d device', '%d devices'); x._('no'); _(\"q\\\"d\");", (id, pl, ctx) => got.push([ id, pl, ctx ]));
	assert.deepStrictEqual(got, [ [ 'a %s', null, null ], [ 'In', null, 'vantage' ], [ '%d device', '%d devices', null ], [ 'q"d', null, null ] ]);
});

test('templates are up to date (node dev/i18n/update.js)', () => {
	assert.deepStrictEqual(run(true), []);
});

test('shared modules have no visible words of their own', () => {
	const dir = path.join(ROOT, 'vantage-addons-common/htdocs/luci-static/resources/vantage/addons');
	for (const f of fs.readdirSync(dir).filter(f => f.endsWith('.js'))) {
		if (f === 'overlay-banner.js' || f === 'nav.js') continue;
		const found = [];
		scanCode(fs.readFileSync(path.join(dir, f), 'utf8'), (id) => found.push(id));
		assert.deepStrictEqual(found, [], f);
	}
});

test('escapes in a source string are decoded, as xgettext does', () => {
	const found = [];
	scanCode("_('From \\u2192 To')", (id) => found.push(id));
	assert.deepStrictEqual(found, [ 'From \u2192 To' ]);
});
