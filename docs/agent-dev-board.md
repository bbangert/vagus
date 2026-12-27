# Agent dev board

The agent-dev-board flavor of the dragon_q6a, rubik_pi3, rock_4d, ha_green and
recomputer_rk3576 firmware runs T3 Code with Claude Code on the board.
Home Assistant Core is disabled. Build, OTA and how to tell a
board's flavor are in [targets.md](targets.md#agent-dev-board-flavor).

On a firmware built without the D-Bus daemon the built-in orchestrator is installed
without the host-bus mount, since the engine refuses a missing bus source and it
would never start. Elsewhere its config is unchanged.

## Two layers

1. **Vagus on the board.** The same release as stock, minus Core. On this
   flavor boot also starts Erlang distribution, writes the node file (below)
   and installs and starts one app, `agent_orchestrator`.
2. **The agents.** The orchestrator app
   (`ghcr.io/bbangert/vagus-agent-orchestrator`) holds the board's one
   claude.ai login and starts T3 Code by default. The owner pairs a desktop
   with the board. For each task the orchestrator creates worker containers from
   `ghcr.io/bbangert/vagus-agent-base` and runs headless Claude in them.

## Owner decisions

**D1, raw dist.** The orchestrator controls the board over plain Erlang
distribution: it gets the node name and cookie and can run any Elixir on the
node. There is no scoped API in between.

**D2, hybrid images.** A fat base image (glibc, arm64, Claude Code
seeded at build and self-updating, the hardware tools) is built in CI and
published to ghcr. Per-task layers are thin and built on the board with
`podman build`.

**D3, one login holder.** Only the orchestrator holds the claude.ai login and
runs the selected backend. Workers are headless `claude -p` and get a copy of the
login in a config dir of their own. No two live sessions share a config dir,
and no agent container has an `ANTHROPIC_API_KEY`. When the owner wants to
drive a worker directly, the orchestrator can start an interactive one that
does its own login.

**D4, firmware flavor.** All the code ships in the base release. The flavor is
picked at build time and runs no Core.

**D5, raw podman workers.** Workers are plain podman containers. The
orchestrator creates them through `Vagus.Runtime.Podman.Cmd` over dist. They
are outside the app lifecycle, and none is ever named `addon_*`.

**D6, Bluetooth on demand (planned).** Vagus's Bluetooth stack will be
stoppable and startable over dist (`Vagus.Bluetooth.stop/0` and `start/0`,
a later phase), so a worker can take the adapter; it runs by default. Until
then the playbook marks those calls "when available", like D8's loader.

**D7, root by design.** The agent (the orchestrator and, through it, its
workers) is root on the board, and that is intended. Tasks load kernel
modules, hand devices over, reconfigure interfaces and build packages. The
guard rails keep the board reachable and recoverable (the A/B slot, heart,
the playbook's never-do list). They do not limit privilege. The board is
expendable. The agent cannot build or flash firmware, so the firmware slots
are never at risk. Anything it breaks on the running system is fixed by a
reboot, a revert to the other slot, or a fresh OTA.

**D8, hot patches.** The agent may hot-load changed modules into the running
Vagus node. Patches are kept under `/data`, each with a note, and loaded at
boot by `Vagus.Patches` (see [Hot patches](#hot-patches)).

## The node file

| | |
|---|---|
| Host path | `/run/vagus/dist/node.json`, on the `/run` tmpfs |
| Mode | file 0640, directory 0750, root:1000 (the image's `agent` group) |
| Content | `{"node": "vagus@<ip>", "cookie": "<cookie>"}`, nothing else |
| Lifetime | Written again on every boot, when dist starts. Gone at reboot. |
| In the container | The directory is bound read-only at `/run/vagus-dist`. `VAGUS_DIST_FILE=/run/vagus-dist/node.json` |

The directory is bound rather than the file, so the container always reads the
current file. The cookie is never in the container's env or in
`podman inspect`. If `/run/vagus/dist` does not exist, dist did not come up,
and creating the container fails instead of binding an empty directory.

The container also gets `CLAUDE_CONFIG_DIR=/data/claude`. Its `/data` is
`/data/addons/data/agent_orchestrator` on the board.

## What the orchestrator may do over dist

Anything (D1, D7). The playbook in the image (`images/agent-orchestrator/CLAUDE.md`)
lists the useful calls: podman through `Vagus.Runtime.Podman.Cmd.run/2`,
Bluetooth stop and start, `VintageNet.configure/3` for a target NIC, and the
board's logs. It also has the never-do list: don't stop the node, don't
reconfigure `eth0` or `wlan0`, don't touch `addon_*` containers or podman's
store, and don't copy the cookie anywhere.

## Hot patches

The agent may replace whole modules in the running Vagus node (D8). A patch is
a directory `/data/vagus/patches/<name>/` holding `NOTES.md` (required: why,
the modules, the source commit, the author session), one or more `*.ex` files
with FULL module sources, and an `enabled` marker (present = load at boot).

The release has no `.ex` sources on the board. Fetch the source for the
running commit from the public `bbangert/vagus` repo, inside the container.
Read the commit with
`vagus eval 'Nerves.Runtime.KV.get_active("nerves_fw_vcs_identifier")'`.

1. Fetch the module's source at that commit.
2. Edit the whole module.
3. Write `NOTES.md` first.
4. Write `<Module>.ex` under `/data/vagus/patches/<name>/`.
5. `vagus eval 'Vagus.Patches.load("<name>")'` compiles every `*.ex` and
   hot-loads the modules: `{:ok, modules} | {:error, reason}`. Any module is
   allowed; the load is logged.
6. Test it on the running node.
7. `vagus eval 'Vagus.Patches.enable("<name>")'`.

Also: `list/0` returns `[%{name, enabled?, modules, loaded?, last_result}]`,
`disable/1` removes the marker, and `unload/1` restores the module from the
release's own `.beam` when there is one, else purges it.

**Boot.** A `:patches` gate right after the tree gate loads every enabled
patch before apps start and records them in `/data/vagus/patches/.boot`. A
boot is marked good in `.boot` once the boot plan has completed and a minute
has passed, or at a clean shutdown after that point. A boot that never gets
there makes the next boot skip ALL patches once, log loudly and write
`/data/vagus/patches/.skipped`. The file means the LAST patch-loading boot
was not marked good; it is removed once a later patch-loading boot is marked
good.

What trips the breaker: a VM death, a heart or watchdog reset, a power cut,
or a reboot before the plan completed plus one minute. A clean reboot inside
that window is a safe false alarm: patches are skipped once, then load
again. A halted boot (a gate failed fatally) is never marked good, so
patches are skipped once after it. Recover with `list/0`, fix the patch or
`disable/1` it, then reboot.

A patch that kills the VM only AFTER that window loops forever. Recover over
ssh: `Vagus.Patches.disable("<name>")` or remove
`/data/vagus/patches/<name>/enabled`, then reboot.

A slow or hanging compile at boot does not block the boot: the gate retries
for 5 minutes, then the boot carries on and the patch finishes loading in the
background. `Vagus.Patches.status()` shows `running?`. Modules still running
old code after a load are reported `in_use` and soft-purged later; nothing is
killed.

**OTA.** Hot-loaded code is lost by an OTA. The patch dir survives, but the
patch was written against the old commit: compare the commit in `NOTES.md`
with the new one, re-fetch the source, re-diff and re-apply.

**Not a PR.** Patches are a per-board record. If one is worth keeping,
tell Ben.

## Lab services

Phase 8 calls for wiring a target board to the dev board. Lab, NFS and USB/IP
are agent flavor only. Their state survives a Vagus restart (Lab keeps it in
`persistent_term`, NFS adopts `/run/nfs/etab`, USB/IP re-reads which devices
`usbip-host` holds) but not a reboot, by design; the orchestrator re-applies
them.

**Target network.** `Vagus.Network.Lab.up(ifname, cidr)` gives an extra USB NIC
a static address (not persisted) and adds an nft forward plus masquerade to the
primary interface only while it is up. `down/1` undoes both and `status/0`
reports. It refuses `eth0`, `wlan0`, `usb0`, `hassio*`, any interface
VintageNet already configures, and a cidr that overlaps the LAN or
`172.30.32.0/23`. DHCP, TFTP and PXE for the target run in a worker, since
`dnsmasq-base` is in the base image. The worker is on the host network, so
`--interface` must name the lab NIC, never `eth0` or `wlan0`, or it answers
DHCP on the LAN:

    podman run -d --name lab-dnsmasq --network=host --cap-add=NET_ADMIN,NET_RAW \
      -v /data/vagus/tftp/<target>:/data/tftp:ro <base image> \
      dnsmasq --keep-in-foreground --interface=<lab NIC> --bind-interfaces \
      --dhcp-range=10.42.0.50,10.42.0.150,12h --enable-tftp --tftp-root=/data/tftp \
      --dhcp-boot=<bootfile>

The base image has no `/data/tftp`, so populate the bind-mounted directory
first with the target's kernel, initrd and bootloader. `/data/vagus/tftp/` is
the suggested place, beside `/data/vagus/nfs/`.

**NFS root.** `Vagus.NFS.export(path, client_cidr)`, `unexport/1` and
`status/0`, agent flavor only. Paths must be under `/data/vagus/nfs/`, and
the server speaks NFSv4 only. Kernel nfsd listens on every interface, so the
per-export client CIDR is the only access control; a `/0` client is refused.
Exports use `subtree_check`, so a client cannot reach outside the exported
directory. The target mounts the path `status/0` reports as `export_path`,
not the one passed to `export/2`: NFSv4 clients walk the server's real
directory tree, and on Nerves `/data` is a symlink to `/root`, so that is
`/root/vagus/nfs/<target>`. Kernel args for the target:

    root=/dev/nfs nfsroot=10.42.0.1:/root/vagus/nfs/<target>,vers=4,tcp rw ip=dhcp

**USB/IP.** `Vagus.USBIP.share("usb:1-1.2")` (the id comes from
`Vagus.Devices.list()` / `GET /hardware/devices`), `unshare/1` and `shared/0`,
agent flavor only. The host side binds the device to `usbip-host` through sysfs;
`usbipd` runs in the privileged host-network container `vagus-usbipd`, from the
base image. On the laptop:

    sudo modprobe vhci-hcd && usbip list -r <board-ip> && sudo usbip attach -r <board-ip> -b 1-1.2

The board's onboard WiFi/Bluetooth device (`usb:1-1.4`, the AIC8800 on the
dragon_q6a) cannot be shared: the chip disconnects and re-enumerates itself
whenever `usbip-host` claims it, so the share is dropped within seconds and the
device returns to its own driver. Share only devices plugged into the board's
USB ports.

The share drops when the device is unplugged. USB/IP has no authentication:
anyone on the LAN who can reach port 3240 can attach a shared device, so share
only for as long as a task needs it. The board must not open a shared device
itself.

**Power.** `Vagus.Power.mqtt(topic, payload)` publishes to the board's own
broker (QoS 1, `retain: true` and `qos:` are options), so smart plugs need no
worker. `:ok` means the message was sent, not acknowledged. Do not use
`retain: true` for plug commands: a retained `ON` fires again whenever the
plug reconnects. Tasmota takes `cmnd/<device>/Power` with `ON` or `OFF`; Shelly Gen1
takes `shellies/<id>/relay/0/command` with `on` or `off`. It returns
`{:error, :no_broker}` when the broker app is not running and
`{:error, {:connect, :rejected}}` when it refuses the login. Two recipes live in
a worker instead:

- `uhubctl -l <hub> -p <port> -a off|on` for hubs with per-port power
  switching; the worker needs `/dev/bus/usb`.
- GPIO relays, with Python `gpiod` or `Circuits.GPIO` against `/dev/gpiochip*`.
  The worker needs `--device /dev/gpiochipN`. Header pin names are
  board-specific, so record them in the task notes.

## Memory

**D9, one shared memory hub on the LAN, not a board-local database.** Every
board's agents use one memory store, served by a hub on a host on the LAN.
Agents need the network anyway (Claude's API), so a LAN dependency adds nothing
the board did not already have, and what one board learns is then visible to all
of them. The hub embeds, so recall is hybrid (meaning plus keywords); `remember`
may return `embedded: false`, which is normal: the embedding is added a few
seconds later. The cost: memory is down whenever the hub is, and the hub has no
auth, so it is LAN-only. Memories are shared across boards and `recall` results
do not say which board wrote them; journals, tasks and device notes are kept
per board. `forget` only reaches memories written from the calling board.

Workers run on the host network by default and reach the memory server below
through `172.30.40.1`. `agentnet` (`172.30.40.0/24`) is internal (no default
route, no DNS, agentnet to LAN dropped), so a worker started with `--network
agentnet` alone has no Claude API access and cannot run `claude -p`; that mode
is only for containers that need nothing but the memory server.

**D10, Vagus forwards, it does not store.** The memory tools are served by the
hub; the optional native app `vagus_memory`, in Vagus's own supervision tree
(agent flavor only), is a reverse proxy to it. The endpoint is MCP's Streamable
HTTP transport at `http://172.30.40.1:8890/mcp` (host-network containers may use
`http://127.0.0.1:8890/mcp`). There is no auth: the bind addresses (gateway and
loopback), a peer check and an `Origin` check are the boundary. Tools: `remember(kind, scope, text,
refs?)`, `recall(query, scope?, k?)`, `journal(task, entry)`,
`device_note(device_id, text)`, `capture_register(path, meta)`, `forget(id,
reason)`.

What Vagus adds and does:

- `X-Vagus-Board` is the board's serial number
  (`Nerves.Runtime.serial_number/0`), always overwritten, never taken from the
  client. No call reaches the hub without one: a board with no serial number
  answers 503, and the hub refuses a request without the header
  (`missing_board`).
- `X-Vagus-Task` is passed through from the client; failing that `?task=`,
  failing that `peer:<ip>`. Any other `X-Vagus-*` header is dropped. A client
  value is used only if it is 1 to 256 printable ASCII characters; otherwise
  the next fallback applies.
- POST and DELETE are forwarded; the response is streamed back, not buffered.
- 503 when `hub_url` is unset or the board has no serial number; 502 when the
  hub is unreachable (3 s connect timeout, 30 s response timeout). Both carry a
  JSON-RPC error body. There is no local fallback.

Free text is redacted for credentials at the hub, and a name, scope, task,
device id or capture path that looks like one is refused (`secret_rejected`).

`worker-config` registers the endpoint in each worker's `.claude.json`
(`mcpServers.vagus-memory` as `{"type": "http", "url": ..., "headers":
{"X-Vagus-Task": "<task>"}}`) and writes the usage rule into the worker's
config-dir `CLAUDE.md`; the orchestrator's entrypoint does the same for itself.

**Setting the hub.** The address is the `hub_url` option of `vagus_memory`,
with no default, so a freshly flashed board answers 503 until it is set:

```sh
POST /addons/vagus_memory/options
{"options": {"hub_url": "http://<hub>:4001/memory/mcp"}}
```

The option is read on every request, so a change applies to the next call with
no restart. `{"options": null}` clears it. A stored value that is not an http(s)
URL with a host, that carries credentials (`user:password@`), or that points
back at this endpoint, also answers 503. Logs and error bodies show the URL
without credentials or query.

**Upgrade.** A board that was running the earlier local store has its installed
`agent_memory` app and its data removed on upgrade. Existing memories are not
migrated, and backups no longer contain agent memory.

## SSH key handout

Released images bake no operator SSH keys, and there is no Core admin panel to
hand out the device key (`Vagus.SSHAccess`) through. So from boot
`Vagus.SSHAccess.Handout` serves that key's private half, unauthenticated, on
port 8891, until you claim the board:

```sh
curl -fsS http://<board-ip>:8891/key -o vagus_key && chmod 600 vagus_key
ssh -i vagus_key root@<board-ip>
iex> Vagus.SSHAccess.Handout.drop()
```

`drop/0` writes `/data/vagus/ssh_handout.claimed` and shuts the listener; once
that file exists the handout never starts again. Nothing else closes it: not
a login, not a timeout. If `drop/0` returns `{:error, reason}` the latch could
not be written; the key stays withheld for the rest of that boot, but the next
boot reopens the handout. Every fetch is logged with the client's address. To
reopen it on a board you can still reach, delete the latch and reboot.

Until someone runs `drop/0`, anyone on the LAN can take the key and get root,
however long the board sits unclaimed. That is accepted: the board is
expendable and never on an untrusted network.

## T3 Code on a trusted LAN

New installs use T3 Code by default starting with orchestrator image 0.5.0.
The worker image still uses headless Claude. Existing installs retain their
installed image across firmware updates. Once the firmware includes the
0.5.0 pin and the image is published, the owner can update an older install
from IEx with `Vagus.App.update("agent_orchestrator", [])`.

If the board already runs a standalone T3 pilot, disable its boot patch
and stop its container before upgrading. Back up and copy its `t3`
and `tunnel` directories into the protected orchestrator's persistent data
directory before updating. Check that neither destination already exists.
Keep the protected app's own `claude` directory. Running both T3 servers
would cause a port conflict.

T3 runs as `agent` on the host network. Port 3773 (`T3_PORT`) accepts LAN
connections. Keep it on a trusted network. A paired operator can run commands
with board root authority through `vagus`. Do not forward this port to the
internet. T3 state and client authorizations live under `/data/t3`. The
project is `/work`, which is ephemeral. Keep durable files under `/data`.
Fresh installations select Claude Sonnet 4.6 and use the existing board
Claude login and memory MCP configuration. Desktop provider credentials
are separate. Claude workers still need the board login.

Once the server is ready, use a private owner console to name and pair it.

```elixir
t3 = fn args ->
  System.cmd("podman", ~w(exec --user agent -e HOME=/home/agent addon_agent_orchestrator t3) ++ args)
end
t3.(["environment", "name", "Rubik Pi 3"])
t3.(["pair"])
```

Open the short-lived app link on the desktop. Keep pairing output out of
logs and chat. Desktop agent delegation requires a separate authorization
under Settings → Environments → Linked environments. T3 rejects the plain
HTTP LAN address for delegation. Use trusted HTTPS, Tailscale or a local
loopback endpoint forwarded over SSH. The stock Nerves SSH service disables
TCP forwarding, so a tunnel needs a separate forwarding service. Keep the
tunnel running while the link is in use. Mint a fresh pairing code for each
client, choose approval-required and leave reverse linking off. See [T3 remote access](https://t3.codes/docs/remote-access).
Verify a new Claude thread can run `vagus ping` and see the memory tools.
After replacement, check the same environment name and thread history.

### Optional SSH tunnel for linked environments

The orchestrator can run an unprivileged forwarding service. To enable it,
use the board project's terminal as `agent` on a trusted network. Create
`/data/tunnel` with mode 0700, then put a dedicated desktop **public** key
in `/data/tunnel/authorized_keys` with mode 0600. Keep the private key on
the desktop. The listener starts at the next container start and generates
a persistent host key. It accepts public keys on port 13722 and permits
local forwarding to the T3 port only. Shell and subsystem sessions are
disabled.

From an authenticated board console, read the public host key with
`System.cmd("podman", ~w(exec --user agent addon_agent_orchestrator cat /data/tunnel/host.pub))`.
Pin that key under `[BOARD]:13722` in the desktop's SSH known_hosts file,
substituting the board hostname for BOARD. Then run on the desktop:

```sh
ssh -NT -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ExitOnForwardFailure=yes \
  -i ~/.ssh/vagus-t3 -p 13722 -L 127.0.0.1:32773:127.0.0.1:3773 agent@BOARD
```

Use `http://127.0.0.1:32773` for the linked environment. The tunnel does
not close the direct LAN listener. To disable forwarding, remove the
authorized_keys file and restart the container at the next planned boot.

## Claude login

Pair T3 first. In the board project's T3 terminal, run `claude auth login`
as `agent`, complete the login and check `claude auth status --json`.
Expect `authMethod` to be `claude.ai`. Start a new Claude thread after login.
Use the same procedure to renew the login. From a host shell with a TTY,
the equivalent command is
`podman exec -it --user agent -e HOME=/home/agent addon_agent_orchestrator claude auth login`.
IEx `cmd/1` cannot answer interactive prompts.

## Claude Remote Control fallback

To select Remote Control, run this as the board owner from IEx before the
next planned boot or app update. The protected app cannot be restarted
through the app API.

```elixir
System.cmd("podman", ~w(exec --user agent addon_agent_orchestrator sh -c) ++ ["echo claude-rc > /data/backend"])
```

Remove `/data/backend` inside the container or write `t3` there to return
to T3. Both choices preserve the T3 environment. A nonempty `AGENT_BACKEND`
overrides the file for standalone containers. Unknown values fail startup.
In fallback mode use the existing tmux session for interactive Claude login.

`claude-loop` runs plain `claude remote-control` in `/work`. If the previous
server stopped within about four hours (Claude Code's own record), that brings
back every session it was serving; otherwise it starts a fresh multi-session
server. Several sessions can be open on one board at once (default capacity
32). They share `/work`, but mostly drive worker containers and the memory MCP.
`RC_ARGS` adds flags to the command. The loop does not use `--continue`, which
restores only one session and leaves a server that cannot open more.

## Headless workers

1. `worker-config <task>` (inside the orchestrator) creates
   `/data/worker-configs/<task>` holding only a copy of the login. It prints
   the board path to mount. Running it again refreshes the copy.
2. Create the worker with `podman run -d --name task-<task> --memory <limit> …`
   through `Cmd.run`. Mount its config dir at `/claude` and its work dir at
   `/work`. `--memory` is always set, because an uncapped worker can OOM the
   board's BEAM.
3. Run Claude in it:
   `podman exec --user agent -e HOME=/home/agent -e CLAUDE_CONFIG_DIR=/claude -w /work task-<task> claude -p "<task>" --output-format stream-json --verbose --permission-mode auto --permission-prompts none`.
4. The last stream-json line carries `session_id`. Continue the same session
   in the same container with `--resume <session_id>`.
5. `podman rm -f task-<task>` when done. The podman store is transient, so
   every worker is gone after a reboot.

Worker output is untrusted. It never goes into `vagus eval` and never decides
board-level actions.

## Protection

For the orchestrator slug (`config :vagus, :orchestrator_app`, set only on
this flavor), `POST /addons/<slug>/stop`, `restart` and `uninstall` return
400 "protected", and so does a partial backup restore that names it. So does
an options POST that carries `boot` or `watchdog`, and nothing else in that
body is applied. The other options still save. The same holds when the app
names itself `self`, and for `Vagus.App.stop/1`, `restart/1`, `uninstall/1`,
`restore/5` and `set/2` called directly, which return `{:error, :protected}`.
An update stays allowed: an image bump is legitimate, and it starts the app
again.

The app is installed with `boot: "auto"` and `watchdog: true`, and every boot
puts them back if they are missing. Within that:

- the watchdog gives up after 5 consecutive restarts, leaving the app stopped
  until the next boot;
- a boot whose `dist` gate fails, or runs out of tries (a missing LAN address
  is not a try, and is waited out), halts there, and the app is not started
  until the next boot;
- the install pulls an image beside the boot, so a pull that fails (an
  offline first boot) leaves no app until a later boot's install succeeds.

Shutdown is unaffected. The boot sequencer halts the app and stops its
container through its own units, not through these calls.

## OTA

The updater only installs the `-agent` asset on this flavor and the stock one
on stock, so an OTA never switches flavors. An OTA restarts the node, which
drops any hot-loaded code; enabled patches reload at boot but need re-checking
against the new commit ([Hot patches](#hot-patches)). `/data` is kept, along
with the login and the task dirs. The node file and the cookie
are new after every boot.

## Security

- Root by design (D7). Whoever drives the orchestrator owns the board.
- The cookie exists only on tmpfs, in a file only root and the image's
  `agent` group (gid 1000) can read, and in the BEAM. It is never on `/data`,
  in env or in `podman inspect`. The `vagus` CLI puts it on its own argv,
  though, and argv (`/proc/<pid>/cmdline`) is readable by any process that
  shares the host PID namespace: every host process, an app with `host_pid`
  (were the orchestrator's protection lifted, through it too), and a worker
  started with `--pid=host`. Never start a worker with `--pid=host`. The next
  orchestrator image reads the cookie at runtime instead of passing it on
  argv (a follow-up).
- The credentials dir (`/data/claude`) belongs to one board's login. It is
  never copied to another board and never mounted into a worker. Workers get
  `worker-config` copies.
- Erlang distribution runs in the clear. A worker on the host network shares
  the board's loopback, so host networking is only for tasks that need it.
- The board is a development appliance. Never share it or expose it to an
  untrusted network.
- Until an operator runs `Vagus.SSHAccess.Handout.drop/0`, the SSH key is
  free to anyone on the LAN ([SSH key handout](#ssh-key-handout)).
