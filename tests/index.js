'use strict';
/* `node --test tests/` resolves the directory to this file (Node takes a
   directory argument as a module path): it loads every *.test.js here and
   in the package suites' subdirectories (tests/<pkg>/). */
const fs = require('fs');
const path = require('path');

const SKIP = new Set([ 'fixtures', 'ucode' ]);
const dirs = [ __dirname ].concat(fs.readdirSync(__dirname, { withFileTypes: true })
	.filter(e => e.isDirectory() && !SKIP.has(e.name)).map(e => path.join(__dirname, e.name)).sort());
for (const d of dirs)
	for (const f of fs.readdirSync(d).filter(f => f.endsWith('.test.js')).sort())
		require(path.join(d, f));
