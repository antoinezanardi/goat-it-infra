# DNS

The `goat-it.fr` zone is hosted at OVH (name servers `dns106.ovh.net` and `ns106.ovh.net`)
with DNSSEC enabled. The records are entered in the OVH panel; this repository only documents
them and verifies them with `scripts/check-dns.sh`. No real VPS address is stored here:
`<VPS_IPV4>` is the public IPv4 address of the host, and the repository is public.

## Records

TTL is the zone default, 3600 seconds. The "Verifier" column marks the records that
`scripts/check-dns.sh` asserts.

| Name | Type | Value | Purpose | Verifier |
| --- | --- | --- | --- | --- |
| `@` | A | `<VPS_IPV4>` | Apex web-game site | yes |
| `www` | A | `<VPS_IPV4>` | `www` alias of the apex | yes |
| `staging` | A | `<VPS_IPV4>` | Preproduction web-game site | yes |
| `www.staging` | CNAME | `staging.goat-it.fr.` | `www` alias of preproduction | yes |
| `admin` | A | `<VPS_IPV4>` | Production web-admin | yes |
| `admin.staging` | A | `<VPS_IPV4>` | Preproduction web-admin (intentionally unauthenticated) | yes |
| `api` | A | `<VPS_IPV4>` | Production API | yes |
| `api.staging` | A | `<VPS_IPV4>` | Preproduction API | yes |
| `@` | MX | `1 mx1.mail.ovh.net.`, `5 mx2.mail.ovh.net.`, `100 mx3.mail.ovh.net.` | OVH mail | yes (presence) |
| `@` | TXT | `v=spf1 include:mx.ovh.com -all` | SPF for the OVH mail senders | yes |
| `@` | TXT | `google-site-verification=<token>` | Search-console verification | no |
| `@` | TXT | `1\|www.goat-it.fr` | OVH web redirect marker | no |
| `@` | CAA | `0 issue "letsencrypt.org"` | Only Let's Encrypt may issue certificates | yes |
| `_dmarc` | TXT | `v=DMARC1; p=none; rua=mailto:dmarc@goat-it.fr; aspf=r` | DMARC policy and reports | yes (presence of `v=DMARC1`) |

There is no AAAA record: the host has no IPv6 address. The verifier fails if any managed name
publishes one.

The six HTTP names are the managed vhosts in `scripts/lib/common.sh`; `www` and `www.staging`
are the only DNS-only aliases. Keep the vhost list and this table in step.

## Verification

`scripts/check-dns.sh` is read-only and uses the `host` command from `bind9-host`, which is
already installed on the host. It checks:

- the seven A names resolve to the same address, and `www.staging` is a CNAME to `staging`;
- no managed name publishes an AAAA record;
- `goat-it.fr` has a DS record (DNSSEC), MX, SPF, and a CAA record that names only
  `letsencrypt.org` for `issue` and `issuewild`;
- an unrecognized CAA property with the critical flag fails, because a CA that does not implement
  it must refuse issuance;
- `_dmarc.goat-it.fr` publishes a `v=DMARC1` TXT record.

It prints one line per assertion and never prints a resolved address, because the nightly audit
posts failures to a public issue. Run it from a workstation, from the VPS, or through the
nightly audit:

```bash
./scripts/check-dns.sh
make dns                      # same command, not part of make check (it needs network access)
```

The checker is also called by `scripts/operations-audit.sh`; a failure opens or updates the
`ops audit` issue like any other failed check. The audit runs on the VPS, so the host resolver
must work for the check to pass.

## Changing records

1. Lower the TTL of the records that will change to 300 and wait for the old TTL to expire.
2. Change the records in the OVH panel.
3. Verify with `./scripts/check-dns.sh` from a workstation and from the VPS.
4. Restore the TTL to 3600.

For a VPS replacement, update the seven A records to the new `<VPS_IPV4>`, keep the CNAME, MX,
SPF, CAA and DMARC records, and issue the certificates after the new host answers. Reduce the
TTL before the move; do not change the MX records for a web-host move.

## Certificates and CAA

Let's Encrypt checks the CAA record at issuance and renewal. The zone states the repository policy:
only `letsencrypt.org` may issue. `scripts/check-dns.sh` requires an `issue` record for
`letsencrypt.org` and rejects an `issue` or `issuewild` record that names another CA; `issuewild`
takes precedence over `issue` for wildcard certificates. The zone publishes no `issuewild` record,
so the `issue` policy also governs wildcard issuance, and an empty `issuewild`
(`0 issuewild ";"`) would deny wildcard certificates. Adopting another CA is a policy change: the
verifier and this page change together.

A restrictive CAA record that excludes the issuing CA blocks the next renewal, not the current
certificate. A missing CAA record puts no restriction on issuance, but the verifier fails until the
policy is published again. A CAA property with the critical flag that the verifier does not
implement also fails the check, because a CA that does not support the tag must refuse issuance.
Verify a renewal after changing CAA with `certbot renew --dry-run` on the host.

## DMARC and mail authentication

`dmarc@goat-it.fr` receives the aggregate reports; the mailbox (or a catch-all) must accept
mail, otherwise the reports bounce. The policy starts at `p=none` so reports can be reviewed
without rejecting legitimate mail. After the reports show that legitimate senders pass SPF and
DKIM, move to `p=quarantine` and then `p=reject`. Confirm DKIM with the OVH mail configuration
before tightening the policy; DMARC alone does not sign outgoing mail.

The verifier only requires a `v=DMARC1` record, so tightening the policy does not require a
script change. Update this page when the policy or the report address changes.
