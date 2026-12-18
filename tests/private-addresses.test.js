'use strict';
/* documentation addresses only, everywhere in the tree */
const test = require('node:test');
const assert = require('node:assert');
const { check, v4bad, v6bad, macBad } = require('../dev/tools/check-addresses');

test('address rules', () => {
	/* the bad ones put together, so this file passes its own check */
	const d = (a, b) => a + '.' + b;
	assert.ok(v4bad(d('10', '1.2.3')) && v4bad(d('172', '20.0.1')) && v4bad(d('100', '64.0.1')) && v4bad(d('169', '254.1.1')));
	assert.ok(!v4bad('192.0.2.1') && !v4bad('198.51.100.7') && !v4bad('203.0.113.2') && !v4bad('127.0.0.1'));
	assert.ok(v6bad('2a01' + ':4f8::1') && !v6bad('2001:db8::1') && !v6bad('fe80::1') && !v6bad('fd00::') && v6bad('fd12' + ':3456::1'));
	assert.ok(macBad('3c' + ':22:fb:00:00:01') && !macBad('00:00:5E:00:53:0a') && !macBad('02:00:5e:12:34:56') && !macBad('02:00:5e:00:53:03'));
});

test('the tree has documentation addresses only', () => {
	assert.deepStrictEqual(check([]), []);
});
