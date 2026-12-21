#!/usr/bin/env bash
# Exercise an ARM64 orchestrator image without a board login or host networking.
set -euo pipefail
image=${1:?usage: agent-backends.sh IMAGE [PREVIOUS_IMAGE]}
name=vagus-backend-test-$$
volume=$(podman volume create "$name")
cleanup() {
  podman rm -f --ignore "$name" >/dev/null
  podman volume rm "$volume" >/dev/null
}
trap cleanup EXIT

start() {
  podman run -d --name "$name" --network none -v "$volume:/data" "${1:-$image}" >/dev/null
}
agent() {
  podman exec --user agent -e HOME=/home/agent "$name" "$@"
}
ready() {
  for _ in {1..60}; do
    # Before the listener starts, the CLI may try to own the same database.
    if agent curl -fsS --max-time 2 http://127.0.0.1:3773/ >/dev/null 2>&1; then
      agent t3 thread list --json | jq -e 'any(.[]; .providerInstanceId == "claudeAgent")' >/dev/null
      return
    fi
    sleep 1
  done
  echo 'T3 did not start with Claude selected' >&2
  return 1
}

remote_control() {
  for _ in {1..20}; do
    if agent tmux has-session -t claude 2>/dev/null; then return 0; fi
    sleep 1
  done
  echo 'Remote Control session missing' >&2
  return 1
}

# Optionally start from the previous release's actual data layout.
if [[ -n ${2:-} ]]; then
  start "$2"
  remote_control
  agent touch /data/claude/upgrade-marker
  podman rm -f "$name" >/dev/null
fi

# Neither fresh installs nor upgrades require a backend selector.
start
ready
if [[ -n ${2:-} ]]; then agent test -f /data/claude/upgrade-marker; fi
agent test ! -e /data/tunnel/host
agent t3 environment name pilot
agent t3 pair >/dev/null
agent sh -c 'echo claude-rc > /data/backend'
podman stop "$name" >/dev/null
podman rm "$name" >/dev/null
start
remote_control
agent rm /data/backend
agent mkdir -m 700 /data/tunnel
agent touch /data/tunnel/authorized_keys
podman rm -f "$name" >/dev/null
start
ready
agent t3 environment name | grep -Fx pilot
agent test -s /data/tunnel/host
agent ssh-keyscan -t ed25519 -p 13722 127.0.0.1 >/dev/null
agent sh -c 'echo invalid > /data/backend'
podman rm -f "$name" >/dev/null
rc=0
podman run --rm --network none -v "$volume:/data" "$image" || rc=$?
[[ $rc == 64 ]]
