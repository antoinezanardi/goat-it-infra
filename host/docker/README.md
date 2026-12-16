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

## Daily image prune

`prune.sh` runs daily at 03:45 UTC with up to 30 minutes of randomized delay. It removes dangling
images older than 14 days (`GOAT_IT_DOCKER_PRUNE_AGE=336h`), then lists the remaining dangling images
by creation time and targets at most the newest 30 (`GOAT_IT_DOCKER_PRUNE_MAX_IMAGES=30`) by
removing the oldest excess one at a time. The 30-image cap is a target, not a guaranteed maximum:
an individual image that cannot be removed is logged and skipped, so more dangling images than the
cap can remain until a later run. It never uses `--all`, never prunes volumes, and keeps the policy
host-wide, including the co-located project's dangling images. A failed age prune or listing fails
the service without updating the completion stamp `/home/debian/goat-it-state/docker-prune.last`.
The nightly audit warns when that record is older than 72 hours.

```bash
sudo install -m 0755 host/docker/prune.sh /usr/local/sbin/goat-it-docker-prune
sudo install -m 0644 host/docker/goat-it-docker-prune.service /etc/systemd/system/
sudo install -m 0644 host/docker/goat-it-docker-prune.timer /etc/systemd/system/
sudo systemctl daemon-reload
```

The service runs as root. Create `/home/debian/goat-it-state` as the deploy user first (the deploy
scripts do); otherwise the first prune run creates it root-owned and later deploys cannot write their
state files.

Preview both phases without changing Docker or writing the record:

```bash
sudo env GOAT_IT_DOCKER_PRUNE_DRY_RUN=1 /usr/local/sbin/goat-it-docker-prune
```

Then enable the timer and run the service once:

```bash
sudo systemctl enable --now goat-it-docker-prune.timer
sudo systemctl start goat-it-docker-prune.service
```

Verify the last run:

```bash
journalctl -u goat-it-docker-prune.service --no-pager
sudo cat /home/debian/goat-it-state/docker-prune.last
docker system df
docker image ls --filter dangling=true
```

Volumes are reviewed manually. Docker volume prune supports only label filters, so there is no safe
age filter; the nightly audit reports the dangling volume count and a warning opens an issue. Never
run `docker system prune -a --volumes` on the shared host.
