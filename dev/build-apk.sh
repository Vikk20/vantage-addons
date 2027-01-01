#!/bin/sh
# Build one package of this repository as an apk (noarch) with apk-tools 3
# `apk mkpkg`, without the OpenWrt SDK, laid out as luci.mk would:
#   htdocs/  -> /www/
#   root/    -> /
#   ucode/   -> /usr/share/ucode/luci/
# conffiles, depends and the postinst/prerm/postrm blocks come from the
# package's Makefile (luci.mk's default postinst when it has none).
#
#   dev/build-apk.sh <package dir>            -> dist/<name>-<ver>-r<rel>.apk
#   APK=apk3 APK_SIGN_KEY=key.pem dev/build-apk.sh <package dir>
#
# Translations (po/<lang>/) are not built here: the SDK makes them.
set -eu
TOP=$(cd "$(dirname "$0")/.." && pwd)
[ $# -eq 1 ] || { echo "usage: $0 <package dir>" >&2; exit 2; }
PKG=$(cd "$1" && pwd)
MK=$PKG/Makefile
[ -f "$MK" ] || { echo "$1: no Makefile" >&2; exit 2; }

APK=${APK:-apk3}
command -v "$APK" >/dev/null 2>&1 || APK=apk
"$APK" mkpkg --help 2>&1 | grep -q -- '--info' || {
	echo "need apk-tools 3 with 'apk mkpkg' (set APK=)" >&2
	exit 1
}

var() { sed -n "s/^$1:=//p" "$MK" | head -n 1; }
# a variable continued over lines with a trailing backslash, joined
long() {
	awk -v k="$1:=" '
		index($0, k) == 1 { on = 1; $0 = substr($0, length(k) + 1) }
		on { l = $0; c = sub(/\\$/, "", l); gsub(/^[ \t]+/, "", l); printf "%s%s", s, l; s = " "; if (!c) exit }
	' "$MK"
}
# a define block of the Makefile, with make's $$ as $
block() {
	awk -v b="define Package/$NAME/$1" '
		$0 == b { on = 1; next }
		on && $0 == "endef" { exit }
		on { gsub(/\$\$/, "$"); print }
	' "$MK"
}

NAME=$(var PKG_NAME)
VERSION=$(var PKG_VERSION)-r$(var PKG_RELEASE)
LICENSE=$(var PKG_LICENSE)
TITLE=$(long LUCI_TITLE)
DESC=$(long LUCI_DESCRIPTION)
# +foo -> foo; the extra (versioned) dependencies as apk writes them
DEPENDS=$(long LUCI_DEPENDS | tr ' ' '\n' | sed -n 's/^+//p' | tr '\n' ' ')
EXTRA=$(long LUCI_EXTRA_DEPENDS | sed 's/ *(\([<>=]*\) *\([^)]*\))/\1\2/g; s/,/ /g')
DEPENDS="$DEPENDS $EXTRA"
DEPENDS=$(echo $DEPENDS)
PROVIDES=$(long PKG_PROVIDES)

B=$TOP/build/$NAME; R=$B/root; S=$B/scripts
rm -rf "$B"; mkdir -p "$R" "$S" "$TOP/dist"
[ -d "$PKG/htdocs" ] && { mkdir -p "$R/www"; cp -a "$PKG/htdocs/." "$R/www/"; }
[ -d "$PKG/root" ] && cp -a "$PKG/root/." "$R/"
[ -d "$PKG/ucode" ] && { mkdir -p "$R/usr/share/ucode/luci"; cp -a "$PKG/ucode/." "$R/usr/share/ucode/luci/"; }
find "$R" -name '.gitkeep' -exec rm -f {} +

# modes: executables by place, everything else 0644 / dirs 0755
find "$R" -type d -exec chmod 0755 {} +
find "$R" -type f -exec chmod 0644 {} +
for d in etc/init.d etc/uci-defaults usr/libexec usr/sbin usr/bin usr/share/rpcd/ucode; do
	[ -d "$R/$d" ] && find "$R/$d" -type f -exec chmod 0755 {} +
done
# ACL and ucode plugins rpcd reads are data; the ucode plugins dir is code
[ -d "$R/usr/share/rpcd/acl.d" ] && find "$R/usr/share/rpcd/acl.d" -type f -exec chmod 0644 {} +

P=$R/lib/apk/packages; mkdir -p "$P"
block conffiles | sed '/^$/d' > "$P/$NAME.conffiles"
: > "$P/$NAME.conffiles_static"
while read -r f; do
	[ -f "$R$f" ] && printf '%s %s\n' "$f" "$(sha256sum "$R$f" | cut -d' ' -f1)" >> "$P/$NAME.conffiles_static"
done < "$P/$NAME.conffiles"
[ -s "$P/$NAME.conffiles" ] || rm -f "$P/$NAME.conffiles" "$P/$NAME.conffiles_static"
( cd "$R" && find . -type f -o -type l | sed 's#^\.##' | sort ) > "$P/$NAME.list"
echo "/lib/apk/packages/$NAME.list" >> "$P/$NAME.list"

# OpenWrt's package scripts: the header of include/package-pack.mk, then
# default_postinst / default_prerm, then the Makefile's own block
hdr='#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. ${IPKG_INSTROOT}/lib/functions.sh
export root="${IPKG_INSTROOT}"
export pkgname="'$NAME'"'
body() { block "$1" | sed '1{/^#!/d}'; }
POSTINST=$(body postinst)
[ -n "$POSTINST" ] || POSTINST='[ -n "${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	killall -HUP rpcd 2>/dev/null
	exit 0
}'
printf '%s\ndefault_postinst\n%s\n' "$hdr" "$POSTINST" > "$S/post-install"
printf '%s\nexport PKG_UPGRADE=1\ndefault_postinst\n%s\n' "$hdr" "$POSTINST" > "$S/post-upgrade"
printf '%s\ndefault_prerm\n%s\n' "$hdr" "$(body prerm)" > "$S/pre-deinstall"
SCRIPTS="--script post-install:$S/post-install --script post-upgrade:$S/post-upgrade --script pre-deinstall:$S/pre-deinstall"
POSTRM=$(block postrm)
if [ -n "$POSTRM" ]; then
	printf '%s\n' "$POSTRM" > "$S/post-deinstall"
	SCRIPTS="$SCRIPTS --script post-deinstall:$S/post-deinstall"
fi
chmod 0755 "$S"/*

WRAP=""
if [ "$(id -u)" != 0 ]; then
	if unshare -r true 2>/dev/null; then WRAP="unshare -r"
	elif command -v fakeroot >/dev/null 2>&1; then WRAP=fakeroot
	else echo "need unshare -r or fakeroot (files must be owned by root)" >&2; exit 1
	fi
fi

OUT=$TOP/dist/$NAME-$VERSION.apk
set -- \
	--info "name:$NAME" \
	--info "version:$VERSION" \
	--info "description:$(echo $DESC)" \
	--info "arch:noarch" \
	--info "license:$LICENSE" \
	--info "origin:$NAME" \
	--info "depends:$DEPENDS" \
	$SCRIPTS \
	--files "$R" \
	--output "$OUT"
if [ -n "$PROVIDES" ]; then
	PROV_VAL=""
	for p in $PROVIDES; do
		case "$p" in
			*=*) PROV_VAL="$PROV_VAL $p" ;;
			*) PROV_VAL="$PROV_VAL $p=$VERSION" ;;
		esac
	done
	set -- --info "provides:$(echo $PROV_VAL)" "$@"
fi
[ -n "${APK_SIGN_KEY:-}" ] && set -- --sign-key "$APK_SIGN_KEY" "$@"
$WRAP "$APK" mkpkg "$@"
echo "${OUT#$TOP/}"
