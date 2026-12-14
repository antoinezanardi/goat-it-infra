#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
SCRIPT="${REPO}/scripts/run-remote-command.sh"
OUTPUT_FILE="${SANDBOX}/github-output"
RUNNER_TEMP="${SANDBOX}/runner-temp"
mkdir -p "${RUNNER_TEMP}"

cat > "${SANDBOX}/bin/ssh" <<'FAKE'
#!/usr/bin/env bash
printf '%s' "${FAKE_SSH_OUTPUT:-}"
exit "${FAKE_SSH_STATUS:-0}"
FAKE

cat > "${SANDBOX}/bin/openssl" <<'FAKE'
#!/usr/bin/env bash
count_file="${SANDBOX}/openssl.count"
count=0
[[ -f "${count_file}" ]] && count="$(cat "${count_file}")"
count=$((count + 1))
printf '%s\n' "${count}" > "${count_file}"
if (( count == 1 )); then
  printf '11111111111111111111111111111111\n'
else
  printf '22222222222222222222222222222222\n'
fi
FAKE

chmod +x "${SANDBOX}/bin/ssh" "${SANDBOX}/bin/openssl"

run_remote() { # capture-output remote-output status
  : > "${OUTPUT_FILE}"
  rm -f "${SANDBOX}/openssl.count"
  run env \
    GITHUB_OUTPUT="${OUTPUT_FILE}" \
    RUNNER_TEMP="${RUNNER_TEMP}" \
    SSH_USER=deploy \
    SSH_SERVER_ADDRESS=example.invalid \
    REMOTE_COMMAND=audit \
    CAPTURE_OUTPUT="$1" \
    FAKE_SSH_OUTPUT="$2" \
    FAKE_SSH_STATUS="$3" \
    "${SCRIPT}"
}

echo "- captured output"
run_remote true $'line one\nline two\n' 0
assert_status 0 "${STATUS}" "succeeds and publishes the output"
assert_contains "${OUT}" "::stop-commands::11111111111111111111111111111111" "stops workflow commands before the remote output"
assert_contains "${OUT}" "::11111111111111111111111111111111::" "resumes workflow commands after the remote output"

output="$(cat "${OUTPUT_FILE}")"
assert_contains "${output}" "remote_output<<22222222222222222222222222222222" "publishes the output with the random delimiter"
assert_contains "${output}" $'line one\nline two\n22222222222222222222222222222222' "closes the value on its own line"

echo "- captured output on a failed command"
run_remote true 'audit failed' 7
assert_status 7 "${STATUS}" "propagates the remote exit status"
assert_contains "$(cat "${OUTPUT_FILE}")" "audit failed" "keeps the failed output"

echo "- output without a trailing newline"
run_remote true 'no trailing newline' 0
output="$(cat "${OUTPUT_FILE}")"
assert_contains "${output}" $'no trailing newline\n22222222222222222222222222222222' "adds the delimiter on its own line"
assert_not_contains "${output}" "no trailing newline22222222222222222222222222222222" "does not merge the delimiter into the value"

echo "- non-captured output"
run_remote false 'plain output' 0
assert_status 0 "${STATUS}" "runs a non-capture command"
assert_contains "${OUT}" "plain output" "prints the remote output"
assert_not_contains "$(cat "${OUTPUT_FILE}")" "remote_output" "does not publish an output when capture is off"

run_remote false 'boom' 5
assert_status 5 "${STATUS}" "propagates a failed non-capture command"

finish_tests
