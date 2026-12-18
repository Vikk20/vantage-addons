// Minimal uci stub for host ucode roam tests
'use strict';

export function cursor() {
	return {
		load: () => true,
		get: () => null,
		get_all: () => ({}),
		set: () => true,
		commit: () => true,
		foreach: () => null
	};
}
