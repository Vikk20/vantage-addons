#!/usr/bin/env python3
"""Write simple-icons-0.0.1.tgz: a tiny invented Simple Icons release
(3 made-up brands) for tests/icons-build.test.js. Deterministic."""
import gzip, io, json, os, tarfile

ICONS = [
	{'title': 'Zorbly', 'slug': 'zorbly', 'hex': '1A2B3C',
	 'source': 'https://www.zorbly.example/brand'},
	{'title': 'Quuxcast', 'slug': 'quuxcast', 'hex': 'ff6600',
	 'source': 'https://press.quuxcast.example/kit',
	 'license': {'type': 'CC-BY-4.0'}},
	{'title': '9Lives', 'slug': '9lives', 'hex': '00AA55',
	 'source': 'https://github.com/ninelives/logo/blob/main/logo.svg',
	 'aliases': {'aka': ['9lives.example']}},
]
PATHS = {
	'zorbly': 'M0 0h24v24H0z',
	'quuxcast': 'M12 0a12 12 0 1 0 0 24 12 12 0 0 0 0-24z',
	'9lives': 'M2 2l20 20M22 2L2 22',
}


def add(tf, name, data):
	ti = tarfile.TarInfo('package/' + name)
	ti.size, ti.mtime, ti.mode = len(data), 0, 0o644
	tf.addfile(ti, io.BytesIO(data))


raw = io.BytesIO()
with tarfile.open(fileobj=raw, mode='w', format=tarfile.USTAR_FORMAT) as tf:
	add(tf, 'package.json', json.dumps({'name': 'simple-icons', 'version': '0.0.1'}).encode())
	add(tf, 'data/simple-icons.json', json.dumps(ICONS, indent=1).encode())
	for slug, d in PATHS.items():
		svg = '<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg">' \
			'<title>%s</title><path d="%s"/></svg>' % (slug, d)
		add(tf, 'icons/%s.svg' % slug, svg.encode())
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'simple-icons-0.0.1.tgz')
with open(out, 'wb') as f:
	f.write(gzip.compress(raw.getvalue(), 9, mtime=0))
