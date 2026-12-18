#!/usr/bin/env python3
"""Flag uses of a function name before its declaration in ucode files.
ucode resolves names lexically at compile time and hoists nothing: a
closure that names a function declared further down reads an undeclared
global at run time. Usage: ucode-forward-refs.py FILE..."""
import re, sys

bad = 0
for path in sys.argv[1:]:
    src = open(path).read()
    # strip comments and strings
    clean = re.sub(r'//[^\n]*', '', src)
    clean = re.sub(r"'(?:\\.|[^'\\\n])*'", "''", clean)
    decls = {}
    for m in re.finditer(r'\b(?:export\s+)?function\s+([A-Za-z_]\w*)\s*\(', clean):
        decls.setdefault(m.group(1), m.start())
    for name, pos in decls.items():
        for u in re.finditer(r'(?<![\w.])' + re.escape(name) + r'\b', clean[:pos]):
            # property keys ("name:") are not references
            if re.match(r'\s*:', clean[u.end():]) and not re.match(r'\s*::', clean[u.end():]):
                continue
            line = clean.count('\n', 0, u.start()) + 1
            print('%s:%d: %s used before its declaration' % (path, line, name))
            bad += 1
sys.exit(1 if bad else 0)
