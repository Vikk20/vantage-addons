// uci stub for host ucode flows tests (loaded via require('uci'))
'use strict';

const state = { configs: {}, commits: [] };

function cursor() {
	return {
		load: () => true,
		get: (c, s, o) => (o == null) ? state.configs[c]?.[s]?.['.type'] : state.configs[c]?.[s]?.[o],
		get_all: (c, s) => state.configs[c]?.[s],
		set: (c, s, o, val) => {
			state.configs[c] ??= {};
			if (val == null)
				state.configs[c][s] = { '.type': o };
			else
				state.configs[c][s][o] = val;
			return true;
		},
		commit: (c) => push(state.commits, c),
		foreach: (c, typ, cb) => {
			for (let n, sec in state.configs[c] ?? {})
				if (sec['.type'] == typ)
					cb(sec);
		}
	};
}

return { state, cursor };
