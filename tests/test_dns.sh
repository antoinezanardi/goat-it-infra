#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
DNS="${REPO}/scripts/check-dns.sh"

# Read-only fake for bind9-host's `host`. Every answer is from TEST-NET-1 (192.0.2.0/24) or
# .invalid, never a real address.
cat > "${SANDBOX}/bin/host" <<'FAKE'
#!/usr/bin/env bash
echo "host $*" >> "${FAKE_DOCKER_LOG}"
type=""
name=""
args=("$@")
for ((index = 0; index < ${#args[@]}; index++)); do
  case "${args[index]}" in
    -t)
      type="${args[index + 1]}"
      index=$((index + 1))
      ;;
    -W | -R) index=$((index + 1)) ;;
    -*) ;;
    *) name="${args[index]}" ;;
  esac
done
if [[ "${FAKE_DNS_QUERY_FAIL:-0}" == "1" ]]; then
  echo ";; no servers could be reached"
  exit 1
fi
if [[ -n "${FAKE_DNS_NXDOMAIN:-}" && "${name}" == "${FAKE_DNS_NXDOMAIN}" ]]; then
  echo "Host ${name} not found: 3(NXDOMAIN)"
  exit 1
fi
case "${type}" in
  A)
    if [[ "${FAKE_DNS_MULTI:-0}" == "1" && "${name}" == "goat-it.fr" ]]; then
      echo "goat-it.fr has address 192.0.2.10"
      echo "goat-it.fr has address 192.0.2.11"
      exit 0
    fi
    address="${FAKE_DNS_ADDRESS:-192.0.2.10}"
    if [[ "${FAKE_DNS_MISMATCH:-0}" == "1" && "${name}" == "api.goat-it.fr" ]]; then
      address="192.0.2.99"
    fi
    echo "${name} has address ${address}"
    ;;
  AAAA)
    if [[ "${FAKE_DNS_AAAA:-0}" == "1" && "${name}" == "goat-it.fr" ]]; then
      echo "goat-it.fr has IPv6 address 2001:db8::1"
    else
      echo "${name} has no AAAA record"
    fi
    ;;
  CNAME)
    if [[ "${FAKE_DNS_CNAME_WRONG:-0}" == "1" ]]; then
      echo "www.staging.goat-it.fr is an alias for other.invalid."
    elif [[ "${FAKE_DNS_CNAME_SUFFIX:-0}" == "1" ]]; then
      echo "www.staging.goat-it.fr is an alias for staging.goat-it.fr.example.net."
    else
      echo "www.staging.goat-it.fr is an alias for staging.goat-it.fr."
    fi
    ;;
  DS)
    if [[ "${FAKE_DNS_NO_DS:-0}" == "1" ]]; then
      echo "goat-it.fr has no DS record"
    else
      echo "goat-it.fr has DS record 12345 13 2 ABCD"
    fi
    ;;
  CAA)
    if [[ "${FAKE_DNS_NO_CAA:-0}" == "1" ]]; then
      echo "goat-it.fr has no CAA record"
    elif [[ "${FAKE_DNS_CAA_WRONG:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 issue "other.invalid"'
    elif [[ "${FAKE_DNS_CAA_EXTRA:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 issue "letsencrypt.org"'
      echo 'goat-it.fr has CAA record 0 issue "other.invalid"'
    elif [[ "${FAKE_DNS_CAA_NO_ISSUE:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 iodef "mailto:security@goat-it.fr"'
    elif [[ "${FAKE_DNS_CAA_ISSUEWILD_WRONG:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 issue "letsencrypt.org"'
      echo 'goat-it.fr has CAA record 0 issuewild "other.invalid"'
    elif [[ "${FAKE_DNS_CAA_ISSUEWILD_EMPTY:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 issue "letsencrypt.org"'
      echo 'goat-it.fr has CAA record 0 issuewild ";"'
    elif [[ "${FAKE_DNS_CAA_EMPTY_ISSUE:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 issue "letsencrypt.org"'
      echo 'goat-it.fr has CAA record 0 issue ";"'
    elif [[ "${FAKE_DNS_CAA_CRITICAL:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 issue "letsencrypt.org"'
      echo 'goat-it.fr has CAA record 128 tbs "unknown"'
    elif [[ "${FAKE_DNS_CAA_CRITICAL_EMPTY:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 issue "letsencrypt.org"'
      echo 'goat-it.fr has CAA record 128 tbs ""'
    elif [[ "${FAKE_DNS_CAA_UPPERCASE:-0}" == "1" ]]; then
      echo 'goat-it.fr has CAA record 0 ISSUE "letsencrypt.org"'
      echo 'goat-it.fr has CAA record 128 IODEF "mailto:security@goat-it.fr"'
    else
      echo 'goat-it.fr has CAA record 0 issue "letsencrypt.org"'
    fi
    ;;
  MX)
    if [[ "${FAKE_DNS_NO_MX:-0}" == "1" ]]; then
      echo "goat-it.fr has no MX record"
    else
      echo "goat-it.fr mail is handled by 1 mx1.invalid."
    fi
    ;;
  TXT)
    if [[ "${name}" == "_dmarc.goat-it.fr" ]]; then
      if [[ "${FAKE_DNS_NO_DMARC:-0}" == "1" ]]; then
        echo "Host _dmarc.goat-it.fr not found: 3(NXDOMAIN)"
        exit 1
      fi
      echo '_dmarc.goat-it.fr descriptive text "v=DMARC1; p=none; rua=mailto:dmarc@goat-it.fr"'
    elif [[ "${FAKE_DNS_NO_SPF:-0}" == "1" ]]; then
      echo 'goat-it.fr descriptive text "1|www.goat-it.fr"'
    else
      echo 'goat-it.fr descriptive text "v=spf1 include:mx.ovh.com -all"'
    fi
    ;;
  *)
    echo "fake host: unsupported type ${type}" >&2
    exit 1
    ;;
esac
exit 0
FAKE
chmod +x "${SANDBOX}/bin/host"

echo "- consistent zone"
run "${DNS}"
assert_status 0 "${STATUS}" "passes on a consistent zone"
assert_contains "${OUT}" "ok A records agree across 7 names" "checks every managed name"
assert_contains "${OUT}" "ok CNAME www.staging.goat-it.fr -> staging.goat-it.fr" "checks the staging alias"
assert_contains "${OUT}" "ok no unexpected AAAA record" "checks the absence of IPv6"
assert_contains "${OUT}" "ok DS goat-it.fr" "checks DNSSEC"
assert_contains "${OUT}" "ok CAA goat-it.fr allows letsencrypt.org only" "checks the certificate authority list"
assert_contains "${OUT}" "ok MX goat-it.fr" "checks mail routing"
assert_contains "${OUT}" "ok SPF goat-it.fr" "checks SPF"
assert_contains "${OUT}" "ok DMARC _dmarc.goat-it.fr" "checks DMARC"
assert_not_contains "${OUT}" "192.0.2.10" "never prints a resolved address"

echo "- address consistency"
FAKE_DNS_MISMATCH=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when a name resolves elsewhere"
assert_contains "${OUT}" "fail A consistency: names disagree (api.goat-it.fr)" "names the disagreeing record"
assert_not_contains "${OUT}" "192.0.2.99" "does not print the unexpected address"
FAKE_DNS_MULTI=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when a name publishes more than one address"
assert_contains "${OUT}" "fail A goat-it.fr: more than one address is published" "reports the multiple addresses"
FAKE_DNS_NXDOMAIN=goat-it.fr run "${DNS}"
assert_status 1 "${STATUS}" "fails when a managed name does not exist"
assert_contains "${OUT}" "fail A goat-it.fr: query failed" "reports the missing name"
FAKE_DNS_QUERY_FAIL=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when the resolver cannot be reached"
assert_contains "${OUT}" "query failed" "reports the resolver failure"

echo "- AAAA and CNAME"
FAKE_DNS_AAAA=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails on an unexpected AAAA record"
assert_contains "${OUT}" "fail AAAA goat-it.fr: an IPv6 address is published" "reports the IPv6 record"
FAKE_DNS_CNAME_WRONG=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails a wrong staging alias"
assert_contains "${OUT}" "expected an alias to staging.goat-it.fr" "reports the wrong alias"
FAKE_DNS_CNAME_SUFFIX=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails an alias target that only contains the expected name"
assert_contains "${OUT}" "expected an alias to staging.goat-it.fr" "reports the longer alias target"

echo "- required records"
FAKE_DNS_NO_DS=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when DNSSEC is not published"
assert_contains "${OUT}" "fail DS goat-it.fr: no DS record" "reports the missing DS"
FAKE_DNS_NO_CAA=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when CAA is missing"
assert_contains "${OUT}" "fail CAA goat-it.fr: no CAA record" "reports the missing CAA"
FAKE_DNS_CAA_WRONG=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when CAA names another CA"
assert_contains "${OUT}" "fail CAA goat-it.fr: a record names another CA (issue other.invalid)" "reports the foreign CA"
FAKE_DNS_CAA_EXTRA=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when a foreign CA is added next to Let's Encrypt"
assert_contains "${OUT}" "fail CAA goat-it.fr: a record names another CA (issue other.invalid)" "reports the extra CA"
FAKE_DNS_CAA_ISSUEWILD_WRONG=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when a wildcard issuer names another CA"
assert_contains "${OUT}" "fail CAA goat-it.fr: a record names another CA (issuewild other.invalid)" "reports the foreign wildcard CA"
FAKE_DNS_CAA_ISSUEWILD_EMPTY=1 run "${DNS}"
assert_status 0 "${STATUS}" "accepts an empty issuewild that denies wildcard certificates"
FAKE_DNS_CAA_EMPTY_ISSUE=1 run "${DNS}"
assert_status 0 "${STATUS}" "accepts an empty issue record next to Let's Encrypt"
FAKE_DNS_CAA_CRITICAL=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails on a critical CAA property the verifier does not implement"
assert_contains "${OUT}" "fail CAA goat-it.fr: a critical property is not understood (tbs)" "reports the critical property"
FAKE_DNS_CAA_CRITICAL_EMPTY=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails on a critical CAA property with an empty value"
assert_contains "${OUT}" "fail CAA goat-it.fr: a critical property is not understood (tbs)" "reports the empty critical property"
FAKE_DNS_CAA_UPPERCASE=1 run "${DNS}"
assert_status 0 "${STATUS}" "matches CAA tags case-insensitively"
assert_contains "${OUT}" "ok CAA goat-it.fr allows letsencrypt.org only" "accepts uppercase issue and critical iodef tags"
FAKE_DNS_CAA_NO_ISSUE=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when CAA has no issue record"
assert_contains "${OUT}" "fail CAA goat-it.fr: no issue record names letsencrypt.org" "reports the missing issue record"
FAKE_DNS_NO_MX=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when MX is missing"
assert_contains "${OUT}" "fail MX goat-it.fr: no MX record" "reports the missing MX"
FAKE_DNS_NO_SPF=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when SPF is missing"
assert_contains "${OUT}" "fail SPF goat-it.fr: the answer does not match the expectation" "reports the missing SPF"
FAKE_DNS_NO_DMARC=1 run "${DNS}"
assert_status 1 "${STATUS}" "fails when DMARC is missing"
assert_contains "${OUT}" "fail DMARC _dmarc.goat-it.fr: query failed" "reports the missing DMARC"

finish_tests
