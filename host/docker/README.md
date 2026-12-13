# Docker host configuration

## Bounded container logs

`daemon.json.example` sets the daemon-wide default to `json-file` with `max-size=10m` and
`max-file=3`. The default applies to containers created after the daemon configuration change;
existing containers keep their current logging configuration and must be recreated to pick it up.
The Compose stacks also set the same limits per service, which overrides the daemon default.

Merge the file into an existing `/etc/docker/daemon.json`; do not replace a populated file. On a
shared host, a daemon restart stops containers that do not use `live-restore`; containers using
`restart: unless-stopped` return automatically. The host runs with `live-restore` off; the stacks
rely on `restart: unless-stopped` to return after a daemon restart. `/etc/docker/daemon.json` on
the host matches this example.

```bash
if [[ -e /etc/docker/daemon.json ]]; then
  echo "Merge the log-driver and log-opts keys into the existing file before validating."
else
  sudo install -m 0644 host/docker/daemon.json.example /etc/docker/daemon.json
fi
sudo dockerd --validate --config-file=/etc/docker/daemon.json
sudo systemctl restart docker
docker info --format '{{.LoggingDriver}}'
docker inspect --format '{{json .HostConfig.LogConfig}}' <container>
```

`docker inspect` shows the effective configuration of a running container. A Compose service can
repeat the same `logging:` block to override the daemon default. Existing containers are not
retrofitted without recreation.

## Weekly image prune

`prune.sh` removes dangling images older than 30 days. It never uses `--all`, never prunes volumes
and records the completion time in `/home/debian/goat-it-state/docker-prune.last`. The nightly audit
warns when that record is older than eight days.

```bash
sudo install -m 0755 host/docker/prune.sh /usr/local/sbin/goat-it-docker-prune
sudo install -m 0644 host/docker/goat-it-docker-prune.service /etc/systemd/system/
sudo install -m 0644 host/docker/goat-it-docker-prune.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now goat-it-docker-prune.timer
sudo systemctl start goat-it-docker-prune.service
```

The service runs as root. Create `/home/debian/goat-it-state` as the deploy user first (the deploy
scripts do); otherwise the first prune run creates it root-owned and later deploys cannot write their
state files.

Preview the command without changing Docker:

```bash
sudo env GOAT_IT_DOCKER_PRUNE_DRY_RUN=1 /usr/local/sbin/goat-it-docker-prune
```

Verify the last run:

```bash
journalctl -u goat-it-docker-prune.service --no-pager
sudo cat /home/debian/goat-it-state/docker-prune.last
docker system df
```

Volumes are reviewed manually. Docker volume prune supports only label filters, so there is no safe
age filter; the nightly audit reports the dangling volume count and a warning opens an issue. Never
run `docker system prune -a --volumes` on the shared host.
