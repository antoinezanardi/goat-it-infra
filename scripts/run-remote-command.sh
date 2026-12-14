#!/usr/bin/env bash
set -euo pipefail

# Runs one command on the Goat It VPS for the deploy composite action. The step passes SSH_USER,
# SSH_SERVER_ADDRESS, REMOTE_COMMAND and CAPTURE_OUTPUT in the environment; GITHUB_OUTPUT and
# RUNNER_TEMP come from the runner.
#
# Remote output is not trusted: a line such as `::error::` must not become a workflow command, and a
# fixed multiline delimiter could truncate the output. Both tokens are random per run.

stop_token="$(openssl rand -hex 16)"
stop_commands_active=0
resume_commands() {
  if [[ "${stop_commands_active}" == "1" ]]; then
    printf '\n::%s::\n' "${stop_token}"
    stop_commands_active=0
  fi
}
trap resume_commands EXIT
echo "::stop-commands::${stop_token}"
stop_commands_active=1

status=0
if [[ "${CAPTURE_OUTPUT}" == "true" ]]; then
  output_file="${RUNNER_TEMP}/remote-command-output"
  # Publish the output even when the command fails: callers report failed runs (the nightly
  # operations audit) from remote_output, and must not lose the report with the exit code.
  ssh \
    -o BatchMode=yes \
    -o ConnectTimeout=15 \
    -o ServerAliveInterval=30 \
    -o StrictHostKeyChecking=yes \
    "$SSH_USER@$SSH_SERVER_ADDRESS" \
    "$REMOTE_COMMAND" | tee "${output_file}" || status=$?
  resume_commands
  delimiter="$(openssl rand -hex 16)"
  while grep -Fxq "${delimiter}" "${output_file}"; do
    delimiter="$(openssl rand -hex 16)"
  done
  {
    echo "remote_output<<${delimiter}"
    cat "${output_file}"
    if [[ -s "${output_file}" && "$(tail -c 1 -- "${output_file}" | wc -l)" -eq 0 ]]; then
      # A value without a trailing newline would merge the closing delimiter into its last line.
      echo
    fi
    echo "${delimiter}"
  } >> "${GITHUB_OUTPUT}"
else
  ssh \
    -o BatchMode=yes \
    -o ConnectTimeout=15 \
    -o ServerAliveInterval=30 \
    -o StrictHostKeyChecking=yes \
    "$SSH_USER@$SSH_SERVER_ADDRESS" \
    "$REMOTE_COMMAND" || status=$?
  resume_commands
fi
exit "${status}"
