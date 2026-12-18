'use strict';
'require baseclass';
'require rpc';

/* What this login may call: the session's own ACL as rpcd keeps it,
   read once a page (session access without an object answers all of it,
   { scope: { object: [ method ] } }, as the dashboard's tile discovery
   reads it). Pages draw a section or a control only when can() says so. */

var callAcls = rpc.declare({ object: 'session', method: 'access', expect: { '': {} } });

function granted(list, method) {
	return Array.isArray(list) && (list.indexOf(method) >= 0 || list.indexOf('*') >= 0);
}

return baseclass.extend({
	acls: null,
	pending: null,

	/* -> Promise of this; a failed read is tried again next time */
	load: function() {
		var self = this;
		if (this.acls) return Promise.resolve(this);
		if (!this.pending)
			this.pending = L.resolveDefault(callAcls(), null).then(function(a) {
				self.pending = null;
				if (a && typeof a === 'object' && !Array.isArray(a)) self.acls = a;
				return self;
			});
		return this.pending;
	},

	/* set from a known answer (tests, or a page that read it already) */
	use: function(acls) {
		this.acls = acls && typeof acls === 'object' ? acls : {};
		return this;
	},

	can: function(object, method) {
		var u = this.acls && this.acls.ubus;
		if (!u || typeof u !== 'object') return false;
		return granted(u[object], method) || granted(u['*'], method);
	},

	/* any method of the object */
	any: function(object) {
		var u = this.acls && this.acls.ubus;
		if (!u || typeof u !== 'object') return false;
		return (Array.isArray(u[object]) && u[object].length > 0) || (Array.isArray(u['*']) && u['*'].length > 0);
	}
});
