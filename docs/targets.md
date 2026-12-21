# Build targets

Vagus builds for several Nerves targets. **All are first-class** — the newer
boards were added alongside `rpi3_64`, not as replacements for it.

| Target | Board | Kernel | Swap | Boot chain | `machine` reported to Core |
| --- | --- | --- | --- | --- | --- |
| `rpi3_64` | Raspberry Pi 3 A+/B/B+ (64-bit) | 6.18 | zram (SD root, `mmcblk*`) | bootcode → `config.txt` → A/B | `raspberrypi3-64` |
| `dragon_q6a` | Radxa Dragon Q6A (QCS6490) | 7.3.8 | `/data` swapfile + zswap (UFS/NVMe root) | EDK2 UEFI → GRUB arm64-efi → A/B | `generic-aarch64` |
| `rubik_pi3` | Thundercomm Rubik Pi 3 (QCS6490) | 7.3.8 (mainline) | `/data` swapfile + zswap (UFS root) | PBL → XBL (SPI NOR) → EDK2 UEFI → GRUB (ESP on UFS) → kernel | `generic-aarch64` |
| `ha_green` | Home Assistant Green (RK3566) | 6.12 (Rockchip vendor) | zram (eMMC root, `mmcblk*`) | stock first stage → U-Boot (SD or eMMC) → A/B; see [ha-green.md](ha-green.md) | `green` |
| `recomputer_rk3576` | Seeed reComputer RK3576 Module Dev Kit | 6.12.81 (Rockchip vendor) | zram (eMMC root, `mmcblk*`) | BootROM → idbloader → mainline U-Boot (eMMC) → A/B; see [recomputer-rk3576.md](recomputer-rk3576.md) | `generic-aarch64` |

Swap is configured at boot by `Vagus.Host.Swap` based on the root medium: `mmcblk*` roots get zram (sized at 50% of RAM with LZ4 compression and `vm.swappiness=150`/`vm.page-cluster=0`), while `sd*`/`nvme*`/`vd*` roots use `/data/swapfile` (33% of RAM, clamped to 1–4 GiB, with zswap and `vm.swappiness=10`). The kernel builds both backends on every target but activates neither by default, so a board running a vagus release without `Vagus.Host.Swap` has no swap at all. The swapfile counts toward `/host/disks/default/usage` (the same `df -k /data` figure as on HAOS), but never appears in add-on backups — they tar per-add-on data directories, not `/data` wholesale.

Logs survive a reboot on every target and flavor: alongside the in-RAM RingLogger, `Vagus.Host.DurableLog` writes `info` and above to `/data/vagus/log/vagus.log`, one line per event (`2026-10-23T05:21:23.456Z [info] module=Vagus.Foo message`, kernel and syslog lines included). It rotates at 2 MB into at most five gzipped files (`vagus.log.0.gz` is the newest), so it never holds more than 12 MB even uncompressed; the cap is small because rpi3_64 boards write it to an SD card. It syncs to disk every second, so a power cut loses at most the last second. To read it over ssh, run `Vagus.Host.DurableLog.tail(200)` for `{:ok, lines}`, the last 200 lines of the current file; the rotated files are plain gzip. If `/data` cannot be written, the board logs one warning and runs without the file. The board's Logger level is `info` (debug lines are not kept, in RingLogger either), so crash reports do not carry the crashed process's state onto `/data`; `Logger.configure(level: :debug)` turns debug back on until the next reboot, and with it the state in crash reports.

All of them are aarch64 on the same toolchain, so `arch` is `aarch64`
everywhere and Core runs the generic `ghcr.io/home-assistant/home-assistant`
image on all of them (no per-machine image).

## Web UI port (0.6.0+)

The HA web UI is at `http://<board>/` (port 80). During fresh-install
onboarding, `:8123` serves a 307 redirect to it and stops listening once
onboarding completes. Boards upgrading from ≤0.5.x move to port 80 at Core's
first restart after the OTA — a one-shot supervisor-side migration of Core's
stored port; the OTA itself forces one Core container recreate, so this
happens automatically. The Supervisor API itself now listens only on
`172.30.32.2:8888`, with a DNAT serving the add-on contract at
`http://supervisor/`.

## Building

```sh
mise run firmware -- rpi3_64        # or: dragon_q6a, rubik_pi3, ha_green
mise run mix-for -- dragon_q6a deps.get
mise run test                       # host tests
```

> **Prefer the `mise run` tasks — they set `MIX_TARGET` *inside* the task, so
> they always win.** An explicit `MIX_TARGET=… mix …` prefix is reliable only
> once the environment is activated (`eval "$(mise env)"`); invoked through
> mise's bare shims it can be re-injected from `.mise.toml` and silently build
> the default target instead of the one you asked for. When in doubt use
> `mise run`, or `mise exec`. `.mise.toml`'s `MIX_TARGET` is the default for
> everything else.

Nerves firmware assembly runs from the Nerves app, not the umbrella root, so
it needs the `mix-for` task (or an activated shell) rather than a bare prefix:

```sh
cd apps/vagus_platform
MIX_TARGET=dragon_q6a mix firmware       # after: eval "$(mise env)"
MIX_TARGET=dragon_q6a mix upload <device-ip>
```

If `mix upload` hangs, or a raw upload reports `subsystem request failed on
channel 0`, the client is sending environment variables. Debian/Ubuntu's
default `/etc/ssh/ssh_config` has `SendEnv LANG LC_*`, and once a client has
sent env, the board's OTP ssh refuses subsystem channels (fwup and sftp alike;
plain `ssh <ip> '<expr>'` still works). `-o SendEnv=-*` did not stop it in
testing. Upload without the system config instead:

```sh
cat ../../_build/dragon_q6a_dev/nerves/images/vagus_platform.fw |
  env -u LANG -u LC_ALL ssh -F /dev/null -s <device-ip> fwup
```

The path follows the build's `MIX_ENV` (`dev` above; `_prod` for a
`MIX_ENV=prod` build). `-F /dev/null` also skips your `~/.ssh/config`, so
pass any key or user options it held on the command line; host keys are
still checked against `~/.ssh/known_hosts`.

The Nerves *system* build alone produces `rootfs.squashfs`, `Image` and
`fwup.conf` — but **no `.fw` bundle**. That comes from `mix firmware` here,
which is why a new board must be wired into `@all_targets` before it can be
flashed at all.

## How a target is wired

Adding a board touches four places:

1. **`@all_targets`** in both `apps/vagus/mix.exs` and
   `apps/vagus_platform/mix.exs` — this gates `nerves_pack`/`vintage_net`.
2. **A system path dep** in `apps/vagus_platform/mix.exs`, scoped by
   `targets:`. Path deps never enter `mix.lock`, so multiple system entries
   cannot conflict; only the selected board's system is fetched and compiled.
3. **`config/<target>.exs`** — imported at the *bottom* of
   `config/target.exs`, so it **overrides** the shared config. A missing file
   for a selected target is a hard failure at config load.
4. **The Nerves system itself**, in the sibling `nerves_system_vagus` repo.

Keep the per-target files minimal. Only genuinely board-specific settings
belong there — currently the vintage_net interface list and `:machine`.
Everything else (`/data/vagus/*` paths, `:engine`, `:addon_data_root`,
`:core_container`, the store repositories) is board-agnostic and stays in
`config/target.exs`.

> **Non-obvious:** vintage_net's `:config` is a list of `{binary, map}`
> tuples, **not** a keyword list, so Elixir's Config deep-merge does not
> apply — a per-target value *replaces* the shared list wholesale. Each board
> must therefore enumerate every interface it wants. `config/target.exs`
> deliberately sets no `:config` default at all.

### Interfaces per board

| Board | Interfaces |
| --- | --- |
| `rpi3_64` | `usb0` (VintageNetDirect, USB gadget), `eth0`, `wlan0` |
| `dragon_q6a` | `eth0` (RTL8125 2.5 GbE), `wlan0` (onboard AIC8800D80) — **no `usb0`**: the USB-C port is power-only; the OTG-capable controller (`usb_1`, the blue USB-A 3.x port, also the EDL port) is wired `dr_mode = "host"`, and a gadget there would cost the only SuperSpeed host port |
| `rubik_pi3` | `eth0` (USB3-attached ASIX AX88179B, `ax88179_178a`, behind a UPD720201 USB3 controller), `wlan0` (AMPAK AP6256/BCM43456-class SDIO, `brcmfmac`) — **no `usb0`**, the board has no USB gadget controller |
| `ha_green` | `eth0` only — no `wlan0` (no WiFi) and no `usb0` (host-only USB); see [ha-green.md](ha-green.md) |
| `recomputer_rk3576` | `eth0` (GMAC0 + RTL8211F GbE), `wlan0` (WQ9201S, out-of-tree `wq_wlan`; its `p2p0` is left unconfigured) — no `usb0` |

### Why `generic-aarch64` for the Q6A and the Rubik Pi 3

It is a real Home Assistant machine, not an invented string — verified
against HA source rather than assumed:

- it is in Supervisor's add-on machine-validation regex (`supervisor/apps/validate.py`)
- it maps to `["aarch64"]` in `supervisor/data/arch.json`
- it is in the frontend's hardware map (`frontend/src/data/hardware.ts`)
- it is HAOS's own **UEFI-capable aarch64** board
  (`operating-system/board/arm-uefi/generic-aarch64`) — exactly this board's
  boot model

A custom `dragon-q6a` string would be unknown to that regex and would render
as an unknown board. `machine` is read at runtime from
`config :vagus, :machine`, so each target (and `:host`/`:test`) sets it
independently; `Vagus.API.StaticData` reads it with `fetch_env!/2` and
**raises** if it is missing, so a new board that forgets to set it fails
loudly instead of silently claiming to be a Raspberry Pi.

`rubik_pi3` reuses the same `"generic-aarch64"` string and the same
rationale — it boots through the same EDK2 UEFI → GRUB arm64-efi chain, just
with XBL in SPI NOR ahead of EDK2 and the ESP living on UFS rather than
eMMC/NVMe.

`ha_green` reports `green`, the machine HAOS itself names this board (it is in
Supervisor's machine regex and `arch.json`). Its `/os/info` board is still not
`green`: see [ha-green.md](ha-green.md).

## dragon_q6a: what is device-proven

Full parity gate, 2026-07-27, on firmware built from merged `main`. This
predates the switch to podman (system v0.5.0): the engine row describes the
balenaEngine stack of that time, and the podman stack has not yet passed the
same gate.

| Capability | Status |
| --- | --- |
| Container engine (balenaEngine v25, since replaced by podman) | daemon self-started, built `hassio`/`bridge` networks, programmed NAT |
| HA Core cold start | 2.33 GB image pull → container running → `:healthy` on `:8123` (pre-0.6.0; Core binds `:80` since the port-80 move) |
| hassio integration | all 20 coordinator endpoints 200; Core mints a `hassio_user`; `hassio: Supervisor` config entry `loaded` |
| DNS | `Vagus.DNS` on `172.30.32.3:53`, resolves external and hassio-internal names |
| Native MQTT (`core_mqtt`) | discovery → Core config entry "MQTT Broker (native)"; session stable over a 6+ minute soak with zero reconnects |
| Container add-on + ingress | `core_configurator` installed, healthy on the bridge, ingress serves real content |
| A/B OTA with containers running | both containers auto-restart on the new slot |
| Core watchdog | hung-Core probe restart and engine-absorbed crash both behave per the ladder |
| Unclean power cycle | ext4 journal recovers, anchors re-bind, containers restart, Core healthy, ingress still serves |
| Pre-existing board capabilities | fastrpc 3/3, Venus `/dev/video0`+`1`, USB3 root hub @ 5000 Mbps, `wlan0` + `hci0` |

### Q6A caveat: an OTA cannot change the kernel cmdline

`fwup.conf` writes `grub.cfg` to the ESP only in its `complete` task (a full
EDL flash). `upgrade.a`/`upgrade.b` carry the rootfs slot and `grubenv`
alone. A device that OTAs into a new version therefore keeps its previous
kernel cmdline — plan a full reflash for any future cmdline change on this
board.

### Ingress and the supervisor anchor

Add-ons that filter on client IP expect ingress traffic to arrive from the
supervisor anchor `172.30.32.2`. In HAOS that is free — the Supervisor is a
container that genuinely holds `.2`. Vagus runs on the **host**, so without an
explicit source bind its connections take the bridge's primary address
(`172.30.32.1`, the gateway) and such add-ons reject them outright.

`config :vagus, :ingress_source_ip` therefore sets the source address both
ingress legs bind to — the plain-HTTP pool and the WebSocket bridge — via
`Vagus.Network.source_bind_opts/0`. It is **target-only**: on `:host`/`:test`
no `.2` is bound and binding would fail `:eaddrnotavail`, so those configs
leave it unset and the helper returns `[]`. An unset or invalid value degrades
to "no source bind" with a warning rather than raising, so a config typo
cannot take ingress down.

This bites any host-run Supervisor emulator, not just this board — it was
found on the Q6A but rpi3_64 had the identical latent gap.

## agent-dev-board flavor

The agent variant starts [T3 Code](agent-dev-board.md#t3-code-on-a-trusted-lan)
with Claude Code by default and skips Home Assistant Core. The rest of the stack (apps, MQTT broker,
podman) is unchanged. It is selected at build time by `VAGUS_FLAVOR=agent-dev-board`; an
unknown value fails the build.

Root by design: on this flavor the board agent (the orchestrator container
and, through it, its workers) has full root access to the board, through
Erlang distribution and podman. That is intentional and desired: a hardware
task may need kernel modules loaded, devices handed over, network interfaces
reconfigured or packages built, and the board exists for that work. The
guard rails are about keeping the board reachable and recoverable (the A/B
slot, heart, the playbook's never-do list), not about limiting privilege. A
board on this flavor is a development appliance, never a shared or exposed
one, and it is expendable: the agent cannot build or flash firmware, so the
firmware slots are never at risk, and anything it does break on the running
system is recovered by a reboot, a revert to the other A/B slot, or a fresh
OTA from the operator's machine, not by design constraints that would get in
the way of the work. The stock flavor is unaffected.

Disabled: the Core stage is skipped at boot even if a Core version is
installed, there is no Core watchdog and no Core provisioning. `/data` still
expands. The Core HTTP routes (`POST /core/start` etc.) are not guarded, so a
deliberate call can still install or start Core (follow-up).

A board still carrying a balena-engine store (pre-0.10.0) can be flashed straight into the flavor; the podman migration then finishes without Core.

Build locally (`NERVES_FW_MISC` is what the system's `fwup.conf` writes into
the slot KV `nerves_fw_misc`; stock builds leave it empty):

```sh
VAGUS_FLAVOR=agent-dev-board NERVES_FW_MISC=agent-dev-board \
  mise run firmware -- dragon_q6a   # or rubik_pi3
```

CI publishes `vagus_dragon_q6a-agent.fw`, `vagus_rubik_pi3-agent.fw`,
`vagus_rock_4d-agent.fw`, `vagus_ha_green-agent.fw` and
`vagus_recomputer_rk3576-agent.fw` next to the stock assets; rpi3_64 is not built with the flavor.

OTA: the updater matches `vagus_<platform>-agent.fw` when running the flavor,
so flavors never cross over. Returning a board to stock is a manual `fwup`
upload of a stock build (see the upload recipe under Building); the next boot
runs Core again.

SSH access: released images of either flavor bake no operator keys. From
boot an agent board serves its device SSH key (the one a stock board hands
out through the admin panel) over plain HTTP until an operator claims it:

```sh
curl -fsS http://<board-ip>:8891/key -o vagus_key && chmod 600 vagus_key
ssh -i vagus_key root@<board-ip>
iex> Vagus.SSHAccess.Handout.drop()
```

`drop/0` latches the device shut for good (`/data/vagus/ssh_handout.claimed`).
Nothing closes the handout automatically, so an unclaimed board keeps offering
the key, and with it root, to anyone on the LAN; accepted for an expendable
dev board. Details in [agent-dev-board.md](agent-dev-board.md#ssh-key-handout).

To tell what a board runs: `Vagus.Flavor.get()` over ssh, or `nerves_fw_misc`
in the firmware KV (set for CI builds). The agent container images and their
lifecycle are documented separately.

## rubik_pi3: what is pending

App wiring only, so far — device bring-up (Phase 3) has not run yet, and
nothing below is device-proven.

### Storage

The onboard 128 GB UFS (4096-byte logical block size, dual LUN) is the boot
and data disk, matching rpi3_64's and dragon_q6a's single-disk model. The
M.2 NVMe slot is enabled and has been verified mountable, but it is not part
of the storage layout.

### Boot chain and flashing

PBL → XBL (SPI NOR) → EDK2 UEFI → GRUB (ESP on UFS) → kernel. The
bootloader lives in SPI NOR and is never reflashed by Vagus; flashing goes
through Qualcomm EDL/QDL (`prog_firehose_ddr.elf` plus the rawprogram/patch
XMLs from Thundercomm) writing the UFS LUN0 image. See
`nerves_system_vagus/rubik_pi3/README.md` for the flashing playbook.

### Kernel and console

Mainline 7.3 kernel with the in-tree `qcom/qcs6490-thundercomm-rubikpi3.dtb`.
Serial console is `ttyMSM0` at 115200.

### Bluetooth

`hci_bcm` over `uart7`, patched with the `BCM4345C5.hcd` firmware blob —
the same AP6256 module that provides `wlan0`.
