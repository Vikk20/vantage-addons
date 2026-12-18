#!/bin/sh
# Build a host ucode (core + fs, math, struct, ...) into dev/.tools/ for
# the test suite: UCODE=dev/.tools/bin/ucode node --test tests/
# Modules whose libraries are missing on the host (ubus, uci, uloop,
# rtnl, nl80211) are left out; tests stub them.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tools=$here/.tools
src=$tools/src/ucode
rev=${UCODE_REV:-master}

mkdir -p "$tools"
if [ ! -d "$src/.git" ]; then
	git clone --quiet https://github.com/jow-/ucode "$src"
fi
git -C "$src" fetch --quiet origin "$rev" && git -C "$src" checkout --quiet FETCH_HEAD

rm -rf "$tools/build"
cmake -S "$src" -B "$tools/build" -DCMAKE_BUILD_TYPE=Release \
	-DCMAKE_INSTALL_PREFIX="$tools" \
	-DCMAKE_INSTALL_RPATH="$tools/lib" \
	-DFS_SUPPORT=ON -DMATH_SUPPORT=ON -DSTRUCT_SUPPORT=ON -DSOCKET_SUPPORT=ON \
	-DDEBUG_SUPPORT=OFF -DLOG_SUPPORT=OFF -DRESOLV_SUPPORT=OFF -DDIGEST_SUPPORT=OFF \
	-DUBUS_SUPPORT=OFF -DUCI_SUPPORT=OFF -DULOOP_SUPPORT=OFF -DRTNL_SUPPORT=OFF \
	-DNL80211_SUPPORT=OFF -DZLIB_SUPPORT=OFF >/dev/null
cmake --build "$tools/build" -j"$(nproc)" >/dev/null
cmake --install "$tools/build" >/dev/null
"$tools/bin/ucode" -e 'print("ucode ok\n")'
