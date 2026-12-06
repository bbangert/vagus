# recomputer_rk3576

The Seeed reComputer RK3576 **Module** Dev Kit: an RK3576 eMMC SoM on the
"reComputer RK3576 IO Board V1.0", 8 GB RAM. Not the older all-in-one
"reComputer RK3576 Dev Kit", which is a different board.

The board system is
[bbangert/nerves_system_recomputer_rk3576](https://github.com/bbangert/nerves_system_recomputer_rk3576),
wrapped by `nerves_system_vagus`'s `recomputer_rk3576` target. Its README
has the boot chain, the eMMC layout, the MaskROM loader file and the
hardware support table; this page covers only what Vagus adds.

![The reComputer RK3576 IO Board, top and bottom, labelled: RK3576 module, RK1820 card, Maskrom and Reset buttons, USB Type-C OTG port, DC IN, GbE, USB, HDMI, microSD, 40-pin header and the 12 V connector for the RK1820 card's power lead](images/recomputer-rk3576-mainboard.webp)

Image: Seeed Studio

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

1. Hold the Maskrom (BOOT) button while applying power, with the USB Type-C
   OTG port cabled to the host.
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
in the middle of the disk, too small for the Home Assistant Core image. The
base system's `ops.fw` has an `expand-data` task that rewrites the GPT to the
real disk size; it refuses a disk whose recorded `nerves_fw_layout` differs
from the layout it was built with. On first boot, before pulling Core,
`Vagus.Provisioner` runs `resize2fs` on `<rootdisk>p5` (a no-op unless an
earlier boot already grew the partition), and, if more than 1 GiB lies past
the partition, `fwup -t expand-data` and then a reboot. It skips the step when
`/root` is not mounted from `<rootdisk>p5` or the disk's logical sector size is
not 512.

Measured: the task run by hand, then a reboot and online `resize2fs`, grew
`/data` from 488 MiB to 56.1 GiB on the 58.2 GiB eMMC, with the loader areas
byte-identical. Not measured: the Provisioner driving that step itself on a
freshly raw-flashed image (the test board was already expanded when Vagus
first booted).

## Measured with Vagus

A local build of the commit that added the target, stock flavor unless
stated; items marked 0.17.0 are from the released build.

- First boot: Vagus validated the firmware, `Vagus.Host` chose the `fast`
  podman profile (8 GB), Core 2026.12.0 was pulled and the onboarding page
  answered on port 80 about 3 minutes after boot (`:8123` redirects there).
- Bluetooth: the supervised `btattach` ran, `hci0` came up and BlueZ listed LE
  devices. 0.17.0: the devices show up in Home Assistant.
- Supervisor API: `/os/info` reports board `recomputer_rk3576`;
  `/network/info` lists `eth0` (primary, with the EEPROM MAC) and `wlan0`; the
  WiFi access-point scan returned networks; `/hardware/info` lists the DRM,
  RGA, MPP and dma-heap nodes.
- 0.17.0: `/os/update` took the board from the local build to the released
  build, which stayed validated across a further reboot. Home Assistant
  onboarding was completed in a browser, and the user LED works.
- Matter Server from the store started and Core connected to it.
- The public
  [`rockchip_probe`](https://github.com/bbangert/ha-bench-addons/tree/main/rockchip_probe)
  bench app (0.2.0), installed from the store, passed 5/5. These are
  capability results, not general performance claims.

| Accelerator | Measured from an app |
| --- | --- |
| NPU | RKNPU driver 0.9.8 with `librknnrt` 2.3.2. The resnet18 reference returns the correct top-5, about 135 inferences per second in a loop |
| GPU | Mali-G52, DDK g29p1. OpenGL ES 3.2 through GBM on `/dev/dri/card0` with no display connected |
| Video (MPP) | Hardware H.264 (`h264d_vdpu383`) and H.265 (`h265d_vdpu383`) decode of the test clips, all 150 frames each; hardware H.264 encode |
| RGA | `RGA_2_PRO`, librga 1.10.5. Letterbox conversion matches the CPU reference, about 2 ms |
| RK1820 card | Eight-core NPU on PCIe via the `rk1820` app; YOLOX-s 640 runs in 34 ms per core (see below) |

- The `agent-dev-board` flavor boots: firmware validated, Bluetooth up, the
  orchestrator app running about a minute after boot.

Not measured: joining WiFi through Home Assistant's network settings (the
board was wired; association itself is covered in the hardware table), HDMI
output, the panel, SD card, USB devices, sustained or thermal load, and the Provisioner
growing `/data` on a freshly raw-flashed image.

## RK1820 card

The card's 2-pin lead goes to the IO board's 12 V "Power Connector" and is the
card's power supply. Unplugged, the kernel logs "PCIe Link Fail, LTSSM is 0x3"
and the card is absent.

With the card present (PCI `1d87:182a`) the system image loads the host driver
`pcie-rkep` about 6 s into boot, creating `/dev/pcie-rkep-0000:01:00.0`. This
needs `nerves_system_recomputer_rk3576` v0.1.1 or later (Vagus 0.17.1); the
kernel there also carries Rockchip's reset-locking fix for the driver.
Boards without the card are unaffected. Everything else comes from the
[`vagus-rk1820`](https://github.com/bbangert/vagus-rk1820) app repository: add
it in the app store, install "RK1820 accelerator" (`rk1820`) and start it; it
starts on every boot. It runs unprivileged with host networking and access to
the card's device node only. Its README has the details.

The app contains no Rockchip files. At first start it downloads Rockchip's
RKNN3 runtime package v1.2.0 from Rockchip's public share on the board (or
uses a copy placed in its config folder), checks it against pinned SHA-256
hashes, pushes the card firmware when the card needs it (after every boot),
runs Rockchip's proxy and publishes the matching client library at
`/share/rk1820/current/lib`. Rockchip publishes the package without a
redistribution licence, which is why Vagus does not ship it. After a reboot the
card was Online and healthy about 40 s into boot with no manual step.

Client apps need `host_network: true`, `devices: ["/dev/dma_heap/system"]`,
`map: [{type: share, read_only: true}]` and
`LD_LIBRARY_PATH=/share/rk1820/current/lib`, in an image with glibc 2.17 or
newer and libstdc++ (the library does not load on musl images such as
Alpine). Models must be converted with
RKNN3-Toolkit 1.2.0; RKNN2 models for the on-chip NPU do not load. The proxy
listens on loopback TCP ports and abstract unix sockets in the host network
namespace without authentication, so every host-network app on the board can
use the card.

The card's fan runs at full speed from power-on until the app has pushed the
firmware; after that the card's firmware controls it (0 % duty at 25-38 C). The
system's `pwm-fan` header is unrelated.

Measured on one NPU core (model run time): MobileNetV2 3.1 ms, YOLOX-s 640
34 ms, YOLOv9-s 640 30 ms, YOLOv9-m 640 69 ms. The card has eight cores; eight
YOLOX-s clients at once, one core each, ran at 40-43 ms each (about 143
passes/s in total). A model's core count is fixed at conversion. Not measured:
accuracy on the card, booting with the card removed, and unplugging the lead
while running.

## Updates and recovery

Later updates are OTA (`/os/update`, assets `vagus_recomputer_rk3576.fw` and
`vagus_recomputer_rk3576-agent.fw`). Recovery from anything, including a bad
loader, is a MaskROM re-flash: the BootROM always runs first.
