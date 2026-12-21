#!/usr/bin/env bash
set -euo pipefail
: "${CLAUDE_CONFIG_DIR:?}"

# An API key in the env silently wins over the claude.ai login and blocks Remote Control.
for v in $(compgen -e | grep '^ANTHROPIC_' || true) CLAUDE_CODE_OAUTH_TOKEN; do
  unset "$v"
done

# The volume arrives root-owned. The config dir is taken back recursively because a
# `podman exec` run as root (not `--user agent`) leaves files the CLI can no longer rewrite;
# the rest of /data (task dirs) is left alone.
mkdir -p "$CLAUDE_CONFIG_DIR"/{projects,sessions,todos,shell-snapshots,statsig,debug,plugins}
chown agent:agent /data /work
chown -R agent:agent "$CLAUDE_CONFIG_DIR"

# These are the CLI's own state keys (written by CLI 2.1.289 after the onboarding,
# "Enable Remote Control?" and workspace-trust prompts); with them Remote Control starts
# with no terminal. `//=` never overwrites: the CLI adds remoteControlMachineId and more
# to the same file.
state="$CLAUDE_CONFIG_DIR/.claude.json"
[ -f "$state" ] || echo '{}' > "$state"
tmp=$(mktemp "$CLAUDE_CONFIG_DIR/.claude.json.XXXXXX")
jq '.hasCompletedOnboarding //= true
    | .remoteDialogSeen //= true
    | .projects["/work"].hasTrustDialogAccepted //= true' "$state" > "$tmp"
chown agent:agent "$tmp"
mv -T -- "$tmp" "$state"

# The orchestrator's own edits to an HTTP entry survive a restart; only an absent entry
# or the retired stdio shape (`command`) is replaced, else an upgraded board never
# gets the HTTP server. worker-config owns its workers' entries and always rewrites.
# Loopback, not the gateway: this container is host-network.
tmp=$(mktemp "$CLAUDE_CONFIG_DIR/.claude.json.XXXXXX")
jq 'if (.mcpServers["vagus-memory"] | type == "object")
       and (.mcpServers["vagus-memory"] | has("command") | not)
    then .
    else .mcpServers["vagus-memory"] = {type: "http", url: "http://127.0.0.1:8890/mcp",
           headers: {"X-Vagus-Task": "orchestrator"}}
    end' "$state" > "$tmp"
chown agent:agent "$tmp"
mv -T -- "$tmp" "$state"

agent_cmd=(setpriv --reuid=agent --regid=agent --init-groups
           env HOME=/home/agent USER=agent TERM=xterm-256color)
as_agent() {
  "${agent_cmd[@]}" "$@"
}

# An explicit override wins over the persisted choice. With neither, use T3.
backend=${AGENT_BACKEND:-}
if [[ -z $backend ]]; then
  backend=t3
  if [[ -f /data/backend ]]; then backend=$(as_agent cat /data/backend); fi
fi
case "$backend" in
  t3)
    # Replace this shell so tini forwards TERM to the T3 launcher.
    exec "${agent_cmd[@]}" /usr/local/bin/start-t3
    ;;
  claude-rc) ;;
  *) echo "Expected backend t3 or claude-rc" >&2; exit 64 ;;
esac

# 200x50: Claude's TUI misrenders at tmux's detached default width.
as_agent tmux new-session -d -s claude -x 200 -y 50 /usr/local/bin/claude-loop

# kill-server HUPs the pane; waiting lets claude end its session inside the 10 s stop
# budget instead of being SIGKILLed along with the container.
# shellcheck disable=SC2329 # invoked by the trap
stop() {
  as_agent tmux kill-server || true
  for _ in $(seq 16); do
    pgrep -u agent -f 'claude remote-control' >/dev/null || break
    sleep 0.5
  done
  exit 0
}
trap stop TERM INT

# `sleep & wait` so the trap fires immediately instead of after the sleep.
while as_agent tmux has-session -t claude 2>/dev/null; do
  sleep 2 & wait $!
done

# claude-loop never returns normally, so a dead session is a failure.
exit 1
