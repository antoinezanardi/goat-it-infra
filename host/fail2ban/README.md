# Fail2ban

`jail.local` is the Goat It admin jail. It references the custom filter `nginx-admin-auth`, which
lives in `/etc/fail2ban/filter.d/` on the VPS.

The filter file has not been captured yet. Capture it during the phase 2 cutover, add it as
`host/fail2ban/filter.d/nginx-admin-auth.conf`, and verify it with:

```bash
sudo fail2ban-client -t
sudo fail2ban-client status nginx-admin-goat
```

Do not guess the filter regex; copy the live file exactly.
