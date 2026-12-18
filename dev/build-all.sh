#!/bin/sh
# Every package of this repository (top-level directories with a
# Makefile), built with dev/build-apk.sh into dist/.
set -eu
TOP=$(cd "$(dirname "$0")/.." && pwd)
for mk in "$TOP"/*/Makefile; do
	"$TOP/dev/build-apk.sh" "$(dirname "$mk")"
done
