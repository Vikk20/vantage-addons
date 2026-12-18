// a module that fails at init: vantage-netd goes on without it (tests only)
'use strict';
return { init: (ctx) => die('broken on purpose') };
