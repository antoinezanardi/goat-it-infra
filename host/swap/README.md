# Swap

A 2 GB swap file gives the 3.7 GiB host an overflow buffer when a container or an ad-hoc command
allocates more memory than expected. It does not replace container memory limits.

## Create the file

Confirm that `/` is ext4 before using `fallocate`:

```bash
findmnt -no FSTYPE /
sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
```

If the filesystem is not ext4, create the file with `dd` instead of `fallocate`.

Add the persistent entry to `/etc/fstab`:

```text
/swapfile none swap sw 0 0
```

## Tuning

`host/sysctl/99-goat-it.conf` sets `vm.swappiness = 10`, which keeps hot pages in RAM and uses swap
mainly for cold pages.

```bash
sudo install -m 0644 host/sysctl/99-goat-it.conf /etc/sysctl.d/99-goat-it.conf
sudo sysctl --system
```

## Verify

```bash
sudo swapon --show
free -h
cat /proc/pressure/memory
```

`/proc/pressure/memory` shows the memory pressure stall information. A non-zero `full avg10` means
all tasks stalled on memory reclaim.

## Rollback

```bash
sudo swapoff /swapfile
sudo sed -i '\|^/swapfile |d' /etc/fstab
sudo rm -f /swapfile
```

Remove `host/sysctl/99-goat-it.conf` from `/etc/sysctl.d/` if the swappiness setting is no longer
wanted.
