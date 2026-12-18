#!/bin/sh
# Install the off-router storage receiver on a Linux server (systemd,
# OpenSSH, Python 3.9+). Run from this directory as root:
#   sudo ./install.sh            install or update
#   sudo ./install.sh --geo      also the monthly GeoIP build timer
# Creates the user vantage-sync (no password; /bin/sh because sshd runs
# forced commands through the user's shell), home /var/lib/vantage-sync
# (0700), and installs the receiver under /usr/local/lib/vantage-sync.
# Router keys are added by hand: see README.md.
set -eu
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "run as root (sudo ./install.sh)" >&2; exit 1; }
command -v python3 >/dev/null || { echo "python3 is needed" >&2; exit 1; }
python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))' || { echo "Python 3.9 or later is needed" >&2; exit 1; }

USER=vantage-sync
HOME_DIR=/var/lib/vantage-sync
LIB=/usr/local/lib/vantage-sync

if ! id "$USER" >/dev/null 2>&1; then
	useradd --system --home-dir "$HOME_DIR" --create-home --shell /bin/sh "$USER"
	passwd -l "$USER" >/dev/null 2>&1 || true
fi
install -d -m 0700 -o "$USER" -g "$USER" "$HOME_DIR" "$HOME_DIR/.ssh" "$HOME_DIR/_shared"
[ -e "$HOME_DIR/.ssh/authorized_keys" ] || install -m 0600 -o "$USER" -g "$USER" /dev/null "$HOME_DIR/.ssh/authorized_keys"

install -d -m 0755 "$LIB"
install -m 0755 vantage-sync-recv "$LIB/vantage-sync-recv"
install -m 0755 geo-update "$LIB/geo-update"
[ -e /etc/vantage-sync.conf ] || install -m 0644 vantage-sync.conf /etc/vantage-sync.conf

if [ "${1:-}" = --geo ]; then
	BUILD=../../tools/geo-build
	[ -f "$BUILD/build.py" ] || { echo "--geo: tools/geo-build/ of this repository is needed next to server/" >&2; exit 1; }
	rm -rf "$LIB/geo-build"
	cp -r "$BUILD" "$LIB/geo-build"
	install -m 0644 vantage-sync-geo.service vantage-sync-geo.timer /etc/systemd/system/
	systemctl daemon-reload
	systemctl enable --now vantage-sync-geo.timer
	echo "GeoIP: monthly build on the 3rd (systemctl start vantage-sync-geo.service runs it now)"
fi

echo "Installed. For each router, append the line its Off-router storage page shows to"
echo "  $HOME_DIR/.ssh/authorized_keys"
echo "(one line per router; the line already carries restrict, from= and the forced command)."
