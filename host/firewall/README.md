# Host firewall

The firewall goal is narrow: only SSH, HTTP and HTTPS are reachable from the internet. Every Docker
port stays on loopback, and each public site is served by host Nginx.

## Inventory

```bash
ss --tcp --listening --numeric --processes
docker ps --format '{{.Names}}\t{{.Ports}}'
sudo ufw status verbose
sudo ufw show added
sudo iptables -S DOCKER-USER
```

Docker publishes ports in the `nat` table before UFW's input rules. A published `0.0.0.0` port is
reachable even when UFW is enabled. Binding the port to `127.0.0.1` in Compose is the control; UFW
does not replace it.

## Co-located Compose stack

The host runs a co-located Compose stack whose Nginx vhosts already proxy its web and API names to
`localhost`. Bind those Compose ports to loopback, and bind its MongoDB ports to loopback as well:

```yaml
ports:
  - "127.0.0.1:<host-port>:<container-port>"
```

Add the same bounded `logging:` block used by `host/docker/daemon.json.example` while recreating the
containers. Validate and recreate:

```bash
cd <co-located-compose-directory>
docker compose config -q
docker compose up -d
```

Keep a stopped environment stopped if it is intentionally down; validate its Compose file with
`docker compose config -q` without starting it.

Remote MongoDB access goes through an SSH tunnel:

```bash
ssh -L <local-port>:127.0.0.1:<mongodb-host-port> <vps-alias>
```

Point the client at `127.0.0.1:<local-port>`. Loopback binding does not add MongoDB authentication;
enable authentication in the co-located stack separately.

## UFW

Add the SSH rule before enabling UFW. Enabling flushes the chains and can drop existing connections.

```bash
sudo ufw --dry-run default deny incoming
sudo ufw --dry-run default allow outgoing
sudo ufw --dry-run allow 22/tcp
sudo ufw --dry-run allow 80/tcp
sudo ufw --dry-run allow 443/tcp
sudo ufw --dry-run logging low
```

Apply the rules, arming a timed revert first so a mistake does not lock out SSH:

```bash
sudo systemd-run --on-active=600 --unit=ufw-revert --collect \
  --timer-property=AccuracySec=1s /usr/sbin/ufw disable
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow 22/tcp
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw logging low
sudo ufw --force enable
```

Verify from a fresh SSH session and from every public URL. Cancel the revert only after both work:

```bash
sudo systemctl stop ufw-revert.timer
sudo ufw status verbose
```

If the stop reports that the unit does not exist, the timer already fired: `sudo ufw status` must
show `active`; re-enable UFW before continuing. Never suppress the stop with `|| true`, because the
armed timer runs `ufw disable` after ten minutes.

Review the effective rules and remove the ones that must not be public. Never remove the SSH rule,
and keep any rule the co-located stack needs:

```bash
sudo ufw status numbered
sudo ufw delete allow <port>
```

Delete by expression rather than by number: numbers are positional and shift after each deletion, and
deleting a number removes only one of the IPv4/IPv6 rules. Re-run `sudo ufw status numbered` after
each change.

If SSH is lost, the timer disables UFW after ten minutes. The provider console and rescue mode remain
the last resort.

Do not use `ufw limit 22/tcp`: the six-connections-per-thirty-seconds threshold collides with
legitimate editor and automation bursts. The SSH `fail2ban` jail uses a 10-minute `findtime`, a
1-hour first ban and a one-week maximum.

## Verification

```bash
sudo ufw status verbose
sudo ufw show listening
ss --tcp --listening --numeric
ss --udp --listening --numeric
sudo iptables -S DOCKER-USER
```

Expected: only 22, 80 and 443 accept external connections; every Docker port shows `127.0.0.1`; no
other public port and no LLMNR port 5355. Run an external port scan from a network outside the host.

## Rollback

```bash
sudo ufw disable
```

Restore the co-located stack's Compose files from their backups and recreate the containers if a
port binding causes a failure.
