import Config

# Board-specific configuration for the Seeed reComputer RK3576 Module Dev Kit
# (RK3576 SoM on the "reComputer RK3576 IO Board V1.0").
#
# Imported at the very bottom of config/target.exs, so anything set here
# OVERRIDES the shared target config. Keep it minimal: only settings that
# genuinely differ between boards belong here.

# Network interfaces. `eth0` is the GMAC0 + RTL8211F GbE; `wlan0` comes from
# the out-of-tree `wq_wlan` driver for the WQ9201S, which the system loads in
# the background before Erlang starts, so it can appear after VintageNet is
# up. The driver also creates `p2p0`, which is left unconfigured. No `usb0`:
# no USB gadget network is set up on this board. `:config` is a list of
# `{binary, map}` tuples, which Config does not deep-merge, so this list is
# the board's whole interface set.
config :vintage_net,
  config: [
    {"eth0",
     %{
       type: VintageNetEthernet,
       ipv4: %{method: :dhcp}
     }},
    {"wlan0", %{type: VintageNetWiFi}}
  ]

# "generic-aarch64", as on rock_4d: HAOS has no RK3576 board, and this is the
# aarch64 machine Supervisor's app machine-validation regex
# (`supervisor/apps/validate.py`) and the frontend's hardware map know. No
# `:dsp_root` or `:dsp_arch`: the RKNPU is not a Hexagon DSP, so `Vagus.DSP`
# reads this board as :unsupported.
config :vagus, :machine, "generic-aarch64"

# The WQ9201S's Bluetooth is plain H4 on UART4 and not attached by the kernel,
# so `Vagus.Bluetooth` attaches it with `btattach`. The WiFi driver pushes the
# Bluetooth firmware, which is why the attach waits for `wlan0`.
config :vagus, :bluetooth_uart_attach,
  tty: "/dev/ttyS4",
  speed: 1_500_000,
  protocol: "h4",
  flow_control: false,
  wait_for_interface: "wlan0"
