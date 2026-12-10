# LLMNR

`99-llmnr.conf` disables LLMNR without touching the DNS stub listener, caching or DNSSEC. The host
keeps `systemd-resolved` enabled for normal name resolution.

## Install

```bash
sudo install -d -m 0755 /etc/systemd/resolved.conf.d
sudo install -m 0644 host/resolved/99-llmnr.conf /etc/systemd/resolved.conf.d/
sudo systemctl restart systemd-resolved
```

A restart is required; the shipped unit has no reload action. Keep a working DNS path and run this
in a low-traffic window.

## Verify

```bash
resolvectl status | grep -m1 'Protocols:'
ss --listening --numeric --processes | grep -E ':5355\b'
systemctl is-enabled systemd-resolved
```

LLMNR listens on port 5355 over UDP and TCP. No output from `ss` means the responder is gone.
`systemd-resolved` must stay enabled: it provides the stub resolver on `127.0.0.53` and DNS caching.
