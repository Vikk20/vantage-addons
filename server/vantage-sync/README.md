# vantage-sync: off-router storage for the Vantage add-ons

The add-ons keep history (performance, data map, Wi-Fi rooms, roam log)
in RAM on the router. To keep it across restarts without writing to the
router's flash, the router pushes it over SSH to a server on your
network and pulls it back after a restart. On the server it is one
system user with one `authorized_keys` line per router; the key can only
store and fetch that router's blobs (a forced command), nothing else.

Needs: Linux with OpenSSH server, systemd (for the optional GeoIP timer),
Python 3.9 or later. No extra packages, no open port beyond SSH.

## Install

1. Copy this directory (`server/vantage-sync/`) to the server.
2. Run `sudo ./install.sh` in it. This creates the user `vantage-sync`
   (home `/var/lib/vantage-sync`, no password) and installs the receiver
   to `/usr/local/lib/vantage-sync/`.
3. On the router: System -> Off-router storage. Enter the server's
   address, port, user (`vantage-sync`) and a router id, then *Save and
   create key*. The page shows one line.
4. Append that line to `/var/lib/vantage-sync/.ssh/authorized_keys` on
   the server. It looks like

       restrict,from="192.0.2.1",command="/usr/local/lib/vantage-sync/vantage-sync-recv home" ssh-ed25519 AAAA... vantage-home

   `restrict` removes pty and forwarding, `from=` limits it to the
   router's LAN address, `command=` pins it to the receiver and to that
   router's id.
5. Back on the router: *Connect*, compare the fingerprint with
   `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the server,
   *Trust this server*, *Test*, then switch storage on.

## What is stored

`/var/lib/vantage-sync/<router id>/<blob>.gz` and two previous
generations (`.1.gz`, `.2.gz`), plus the last copy of each of the 14
previous days (`.d-YYYY-MM-DD.gz`). Limits (`/etc/vantage-sync.conf`): 64 MiB
per router, 4 MiB per blob. Each request is logged as one line through
sshd (journald): time, router, verb, blob, size, result; never content.

## GeoIP (optional)

`sudo ./install.sh --geo` (with `tools/geo-build/` of this repository
next to `server/`) installs a monthly timer (the 3rd, 04:30) that builds
the GeoIP database and publishes it in `/var/lib/vantage-sync/_shared/`,
where every router's key may read it.

## Remove

    sudo systemctl disable --now vantage-sync-geo.timer
    sudo rm -rf /usr/local/lib/vantage-sync /etc/systemd/system/vantage-sync-geo.* /etc/vantage-sync.conf
    sudo userdel -r vantage-sync

## Tests

    python3 -m unittest server/vantage-sync/test_recv.py
