// tiny assertions for the ucode suites (tests/ucode.test.js runs them)
'use strict';

let n = 0, fails = 0;

export function eq(got, want, msg) {
	n++;
	let g = sprintf('%J', got), w = sprintf('%J', want);
	if (g !== w) {
		fails++;
		warn(sprintf('not ok %d - %s\n  got:  %s\n  want: %s\n', n, msg ?? '', g, w));
	}
}

export function ok(cond, msg) {
	n++;
	if (!cond) {
		fails++;
		warn(sprintf('not ok %d - %s\n', n, msg ?? ''));
	}
}

export function done() {
	print(sprintf('%d checks, %d failed\n', n, fails));
	exit(fails ? 1 : 0);
}
