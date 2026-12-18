#!/usr/bin/env python3
"""Build root/usr/share/vantage-addons/apps.json from apps/apps.tsv."""

import argparse
import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
PKG = os.path.dirname(HERE)
DEFAULT_TSV = os.path.join(HERE, 'apps.tsv')
DEFAULT_OUT = os.path.join(PKG, 'root/usr/share/vantage-addons/apps.json')

CATS = {
	'call', 'video', 'music', 'social', 'game', 'store', 'cloud',
	'work', 'ai', 'shop', 'smart', 'vpn', 'dns', 'p2p', 'ads', 'web'
}
ID_RE = re.compile(r'^[a-z0-9][a-z0-9_-]{0,31}$')
PORT_RE = re.compile(r'^(tcp|udp)/(\d+)(?:-(\d+))?$')


def csv_list(s):
	return [x.strip() for x in (s or '').split(',') if x.strip()]


def parse_tsv(path):
	apps = []
	seen = set()
	with open(path, encoding='utf-8') as f:
		for lineno, raw in enumerate(f, 1):
			line = raw.rstrip('\r\n')
			if not line or line.startswith('#'):
				continue
			cols = line.split('\t')
			if len(cols) < 9:
				raise ValueError('%s:%d: expected >= 9 tab-separated fields, got %d' % (path, lineno, len(cols)))
			while len(cols) < 10:
				cols.append('')
			aid, name, cat, dom, media, owners, owner_unique, ports, call, icon = [c.strip() for c in cols[:10]]
			if not ID_RE.match(aid) or aid in seen:
				raise ValueError('%s:%d: invalid or duplicate id %r' % (path, lineno, aid))
			seen.add(aid)
			if cat not in CATS:
				raise ValueError('%s:%d: unknown category %r' % (path, lineno, cat))
			plist = csv_list(ports)
			for p in plist:
				m = PORT_RE.match(p)
				if not m:
					raise ValueError('%s:%d: invalid port spec %r' % (path, lineno, p))
				a = int(m.group(2))
				b = int(m.group(3) or m.group(2))
				if a < 1 or b > 65535 or a > b:
					raise ValueError('%s:%d: port out of range %r' % (path, lineno, p))
			entry = {
				'id': aid,
				'name': name,
				'cat': cat,
				'dom': csv_list(dom),
				'media': csv_list(media),
				'owners': csv_list(owners),
				'owner_unique': owner_unique == '1',
				'ports': plist,
				'call': call == '1',
			}
			if icon:
				entry['icon'] = icon
			apps.append(entry)
	return {'v': 1, 'apps': apps}


def main():
	ap = argparse.ArgumentParser(description='Generate apps.json from apps.tsv')
	ap.add_argument('--tsv', default=DEFAULT_TSV)
	ap.add_argument('--out', default=DEFAULT_OUT)
	ap.add_argument('--check', action='store_true')
	args = ap.parse_args()

	data = parse_tsv(args.tsv)
	text = json.dumps(data, indent=2, ensure_ascii=False) + '\n'
	if args.check:
		cur = open(args.out, encoding='utf-8').read() if os.path.exists(args.out) else None
		if cur != text:
			sys.stderr.write('out of date: %s (run luci-app-vantage-flows/apps/build.py)\n' % args.out)
			return 1
		return 0
	os.makedirs(os.path.dirname(args.out), exist_ok=True)
	with open(args.out, 'w', encoding='utf-8') as f:
		f.write(text)
	print('wrote %s (%d apps)' % (args.out, len(data['apps'])))
	return 0


if __name__ == '__main__':
	sys.exit(main())
