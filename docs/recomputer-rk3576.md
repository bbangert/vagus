# recomputer_rk3576

The Seeed reComputer RK3576 **Module** Dev Kit: an RK3576 eMMC SoM on the
"reComputer RK3576 IO Board V1.0", 8 GB RAM. Not the older all-in-one
"reComputer RK3576 Dev Kit", which is a different board.

The board system is
[bbangert/nerves_system_recomputer_rk3576](https://github.com/bbangert/nerves_system_recomputer_rk3576),
wrapped by `nerves_system_vagus`'s `recomputer_rk3576` target. Its README
has the boot chain, the eMMC layout, the MaskROM loader file and the
hardware support table; this page covers only what Vagus adds.

## Hardware as Vagus uses it

| | |
| --- | --- |
| Storage | eMMC only (`/dev/mmcblk0`, 512-byte sectors); data on `/dev/mmcblk0p5`. No UFS, no SPI NOR |
| Network | `eth0` (GbE) and `wlan0` (WQ9201S, out-of-tree `wq_wlan`). The driver also creates `p2p0`, which Vagus leaves unconfigured. No `usb0` |
| WiFi | WPA2-PSK and WPA3-SAE association both work |
| Bluetooth | H4 over `/dev/ttyS4`, attached by Vagus once `wlan0` exists (see below) |
| `machine` | `generic-aarch64` |

### Bluetooth

The WQ9201S's Bluetooth side is not a kernel-attached controller. The WiFi
driver pushes the Bluetooth firmware, so `hci0` can only be attached after
`wlan0` appears. `config/recomputer_rk3576.exs` sets
`:bluetooth_uart_attach`, and `Vagus.Bluetooth` then runs

```sh
btattach -B /dev/ttyS4 -N -P h4 -S 1500000
```

as a supervised daemon ahead of `bluetoothd`. `hci0` exists only while it
runs; if it exits, `bluetoothd` and the Improv group restart with it.
`Vagus.Bluetooth.stop/1` stops it too, so on the agent-dev-board flavor a
worker that takes over Bluetooth must attach the UART itself.

Measured on the board: `btattach -B /dev/ttyS4 -N -P h4 -S 1500000` started
after `wlan0` exists gives `hci0` (UART) with a real address, and
`bluetoothd` (BlueZ 5.86) discovers LE devices. No rfkill step is needed.
BlueZ up to at least 5.87 built against glibc >= 2.42 needs upstream commit
`12f5eb726c6e` for `btattach -S`, which the system carries as a patch.

## First install

Over MaskROM with upstream `rkdeveloptool` (Debian's package lacks `cs`);
no serial console is needed. Build the image from the firmware with
`fwup -a -d recomputer.img -t complete -i vagus_recomputer_rk3576.fw`, then:

1. Hold BOOT while applying power, with the Type-C OTG port cabled to the host.
2. `rkdeveloptool db <rk3576 loader>`
3. Wait about 10 s, then `rkdeveloptool ld`. A `cs` sent sooner fails and
   writes nothing.
4. `rkdeveloptool cs 1` (eMMC)
5. `rkdeveloptool wl 0 recomputer.img`
6. `rkdeveloptool rd`

The loader file and the full sequence are in the base system's README
("First flash over MaskROM").

MaskROM read-back (`rl`) is only valid below LBA 65536 (32 MiB): past it the
loader returns filler with a success exit code. Writes are not limited.

After a raw image write `/data` is the image's 512 MiB, with the backup GPT
in the middle of the disk. Nothing grows it on this board yet: the system's
`ops.fw` has no `expand-data` task, so `Vagus.Provisioner`'s expand step
cannot. 512 MiB does not hold the Home Assistant Core image.

## Updates and recovery

Later updates are OTA (`/os/update`, assets `vagus_recomputer_rk3576.fw` and
`vagus_recomputer_rk3576-agent.fw`). Recovery from anything, including a bad
loader, is a MaskROM re-flash: the BootROM always runs first.
