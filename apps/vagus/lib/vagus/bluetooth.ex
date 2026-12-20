defmodule Vagus.Bluetooth do
  @moduledoc """
  Daemons-only slice of the `Bluez` stack: `dbus-daemon --system` and
  `bluetoothd -E` as `MuonTrap`-supervised OS processes, plus the vendored
  rebus runtime and the `Bluez.BusReady` gate they ride on — everything in
  `Bluez.children/1` up to and including the `:bluetoothd` child, nothing
  after it.

  HA Core is the BLE consumer on this system: its container gets `/run/dbus`
  bound read-only (real-Supervisor parity, `MOUNT_DBUS`) and habluetooth
  drives the adapter over BlueZ's D-Bus API. Vagus deliberately does not
  start the bluez library's scanning/GATT/audio clients — a second scanner
  would compete with Core for the radio and burn CPU D-Bus-decoding adverts
  nobody consumes. Slicing by child id (not position) keeps the cut robust
  to upstream reordering while inheriting the library's hardware-proven
  daemon specs (socket cleanup, machine-id, restart budget rationale).

  Started from `target_children/0` only. `start_link/1` returns `:ignore`
  when either daemon binary is absent (e.g. a system built without
  `BR2_PACKAGE_BLUEZ5_UTILS`) so a misbuilt firmware degrades to "no
  Bluetooth" instead of an app-toppling supervision crash loop.

  The tree is this `:one_for_one` supervisor holding a single child,
  `Vagus.Bluetooth.Stack` (`:rest_for_one`), which holds the daemon slice
  and then the Improv-over-BLE Wi-Fi provisioning group + its reaper (see
  `Vagus.Improv` / `Vagus.Improv.Reaper`), mounted per improv's contract:
  appended last, so a `bluetoothd` restart rebuilds the group while an
  Improv fault never disturbs the daemons. The group idles disarmed on an
  online boot and is reaped once the network is up; disable entirely with
  `improv: false` in opts.

  `stop/1` / `start/1` / `status/1` let the agent-dev-board orchestrator
  release the host stack over distribution so a worker container can own
  `hci0` with its own `bluetoothd`, then take it back. Stopping takes the
  whole stack down, `dbus-daemon` included, and removes its
  `/run/dbus/system_bus_socket` (dbus-daemon leaves the file behind on
  SIGTERM): every `/run/dbus` bind — HA Core's and each `host_dbus: true`
  app's — then holds no bus until `start/1`, which is why `stop/1` refuses
  while such an app is started. `start/1` brings the Improv tail back with
  the daemons; it cannot arm again this boot and the Reaper removes it once
  the network is up. The stopped state lives in this supervisor only — a
  restart of `Vagus.Bluetooth` itself (or a reboot) brings the stack back.
  This is a consistency API for a root agent, not a guard against it.

  ## UART attach

  A board whose controller is a bare H4 UART the kernel does not attach sets
  `config :vagus, :bluetooth_uart_attach` (or passes `:uart_attach`):

      tty: "/dev/ttyS4", speed: 1_500_000, protocol: "h4",
      flow_control: false, wait_for_interface: "wlan0"

  The stack then runs `btattach` (`:btattach_path`) as a `MuonTrap.Daemon`
  just before `bluetoothd`. `hci0` lives exactly as long as `btattach`, so
  under `:rest_for_one` its exit restarts `bluetoothd` and the Improv tail.
  Ordering is restart coupling, not readiness: MuonTrap returns from init as
  soon as `:wait_for` is set, so `bluetoothd` starts without `hci0` and
  picks the adapter up when the attach completes.

  The daemon's `:wait_for` waits, without blocking the Stack's start and
  with no timeout, until `wait_for_interface` is present (the WiFi driver
  that loads the controller's firmware creates it), then `:settle_ms`
  (default 7 s) more. An attach that never becomes ready thus costs
  Bluetooth only. The config is validated when read (required keys and
  types, `tty` under `/dev/` and existing); a missing `btattach` binary or
  any invalid config drops the attach with a warning and leaves the rest of
  the stack as without it. Unset, the child list is `Bluez.children/1`'s
  slice unchanged. `stop/1` takes `btattach` down with the daemons, so a
  worker taking over `hci0` there must attach the UART itself.
  """

  use Supervisor

  require Logger

  alias Vagus.Bluetooth.Stack

  @default_dbus_daemon "/usr/bin/dbus-daemon"
  @default_bluetoothd "/usr/libexec/bluetooth/bluetoothd"
  @default_btattach "/usr/bin/btattach"

  # The vendor's own script waits a few seconds after wlan0 before attaching.
  # Above 6 s, a btattach that exits at once (busy tty, controller not ready)
  # stays under the Stack's 10-restarts-in-60-s budget, so a broken controller
  # costs Bluetooth, not the app.
  @uart_settle_ms 7_000

  @attach_required [:tty, :speed, :protocol, :flow_control, :wait_for_interface]

  # `:unknown` is an app whose process did not answer the listing: its
  # container may well be up, so it blocks like a started one. Any other
  # state blocks only while the container still runs (`alive?`): an `:error`
  # app whose URL probe failed is not stopped when the watchdog cannot act.
  # An operation in flight (`busy`) blocks whatever the state reads: the app
  # process postpones engine events until it ends, so a start can already
  # have its container up while the snapshot still says `:stopped`.
  @in_use_states [:startup, :started, :unknown]

  # Past muontrap's SIGTERM -> 500 ms -> SIGKILL -> reap sequence, so only a
  # wedged wrapper runs into it.
  @os_exit_timeout_ms 3_000
  @os_exit_poll_ms 50

  # `:global` sleeps a random up-to 250, 500 and 1000 ms between these
  # retries, so a caller that cannot get the lock gives up within 1.75 s.
  @lock_retries 3

  @daemon_comms %{
    "dbus-daemon" => :dbus_daemon,
    "bluetoothd" => :bluetoothd,
    "btattach" => :bt_uart_attach
  }

  def start_link(opts \\ []) do
    # Normalize the daemon paths INTO opts before anything reads them, so the
    # existence check here and the child specs `Bluez.children/1` builds can
    # never disagree — Bluez applies its own defaults for these keys, which
    # happen to match @default_* today but aren't contractually tied to them.
    opts =
      opts
      |> Keyword.put_new(:dbus_daemon_path, @default_dbus_daemon)
      |> Keyword.put_new(:bluetoothd_path, @default_bluetoothd)
      |> put_uart_attach()

    if daemons_present?(opts) do
      Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
    else
      Logger.warning(
        "Vagus.Bluetooth: #{opts[:dbus_daemon_path]} or #{opts[:bluetoothd_path]} missing; Bluetooth daemons not started"
      )

      :ignore
    end
  end

  # Only a valid attach adds keys, so an unconfigured board's Stack gets the
  # same start args as before the option existed. Validated here, once: an
  # optional board shim must only ever degrade Bluetooth, never crash the
  # Stack while its child specs are built.
  defp put_uart_attach(opts) do
    case Keyword.get_lazy(opts, :uart_attach, fn ->
           Application.get_env(:vagus, :bluetooth_uart_attach)
         end) do
      nil ->
        opts

      attach ->
        opts = Keyword.put_new(opts, :btattach_path, @default_btattach)

        case attach_error(attach, opts[:btattach_path]) do
          nil ->
            Keyword.put(opts, :uart_attach, attach)

          reason ->
            Logger.warning("Vagus.Bluetooth: #{reason}; UART not attached")
            Keyword.delete(opts, :uart_attach)
        end
    end
  end

  defp attach_error(attach, btattach_path) do
    cond do
      not Keyword.keyword?(attach) ->
        "invalid :bluetooth_uart_attach (not a keyword list)"

      key = Enum.find(@attach_required, &(not attach_valid?(&1, attach[&1]))) ->
        "invalid :bluetooth_uart_attach (#{key} missing or invalid)"

      Keyword.has_key?(attach, :settle_ms) and not attach_valid?(:settle_ms, attach[:settle_ms]) ->
        "invalid :bluetooth_uart_attach (settle_ms invalid)"

      not File.exists?(btattach_path) ->
        "#{btattach_path} missing"

      not File.exists?(attach[:tty]) ->
        "#{attach[:tty]} does not exist"

      true ->
        nil
    end
  end

  # `/dev/` keeps btattach from parsing the tty as an option.
  defp attach_valid?(:tty, v), do: is_binary(v) and String.starts_with?(v, "/dev/")
  defp attach_valid?(:speed, v), do: is_integer(v) and v > 0
  defp attach_valid?(:protocol, v), do: is_binary(v) and v =~ ~r/^[a-z0-9]+$/
  defp attach_valid?(:flow_control, v), do: is_boolean(v)
  defp attach_valid?(:wait_for_interface, v), do: is_binary(v) and v != ""
  defp attach_valid?(:settle_ms, v), do: is_integer(v) and v >= 0

  @doc """
  Whether the firmware ships both daemons, which is what decides that this
  stack starts and so that a system bus appears at `/run/dbus`. Takes the same
  `:dbus_daemon_path`/`:bluetoothd_path` options as `start_link/1`.
  """
  @spec daemons_present?(keyword()) :: boolean()
  def daemons_present?(opts \\ []) do
    File.exists?(Keyword.get(opts, :dbus_daemon_path, @default_dbus_daemon)) and
      File.exists?(Keyword.get(opts, :bluetoothd_path, @default_bluetoothd))
  end

  # A string segment: aliasing `Stack` here would nest the full module name
  # under `name` and no longer match the Reaper's default target.
  @spec stack_name(module()) :: module()
  # name is the start-up :name option, not request input.
  # sobelow_skip ["DOS.ModuleConcat"]
  def stack_name(name), do: Module.concat(name, "Stack")

  @impl Supervisor
  def init(opts) do
    stack_name = stack_name(Keyword.get(opts, :name, __MODULE__))

    # The crash-loop budget is the Stack's own (10 in 60 s). Zero here keeps
    # escalation as it was before the split: a Stack that gives up takes
    # this supervisor down at once, so Vagus.Supervisor sees one exit and
    # spends one restart of its own. `terminate_child`/`restart_child` from
    # stop/start count against neither.
    Supervisor.init([{Stack, Keyword.put(opts, :stack_name, stack_name)}],
      strategy: :one_for_one,
      max_restarts: 0,
      max_seconds: 1
    )
  end

  @doc """
  The Stack's full child list: the daemon slice plus (unless `improv: false`)
  the Improv provisioning tail. Public for child-order tests.
  """
  @spec children(keyword()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children(opts \\ []) do
    daemon_children(opts) ++ improv_children(opts)
  end

  # Explicit `false` match (not truthiness) so a future config-driven
  # value like `nil`/`"false"` fails loudly instead of silently toggling.
  defp improv_children(opts) do
    case Keyword.get(opts, :improv, true) do
      false -> []
      true -> [Vagus.Improv.supervisor_child(), Vagus.Improv.Reaper]
    end
  end

  @doc """
  The daemon prefix of `Bluez.children/1`: every child up to and including
  the `:bluetoothd` spec, with the UART attach (when `:uart_attach` is set)
  just before `bluetoothd`. Public for child-order tests (mirrors upstream's
  exposed `children/1`).
  """
  @spec daemon_children(keyword()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  def daemon_children(opts \\ []) do
    case Enum.split_while(Bluez.children(opts), &(child_id(&1) != :bluetoothd)) do
      {prefix, [bluetoothd | _clients]} ->
        # Ordering couples restarts (a btattach death restarts bluetoothd); it
        # is not readiness. bluetoothd starts without hci0 and picks it up
        # once the attach completes.
        prefix ++ uart_attach_children(opts) ++ [bluetoothd]

      {_all, []} ->
        # Upstream contract change — fail loud at startup, not with a
        # silently client-inclusive tree.
        raise "Bluez.children/1 has no :bluetoothd child; bluez #{Application.spec(:bluez, :vsn)} incompatible"
    end
  end

  defp child_id(%{id: id}), do: id
  defp child_id(_), do: nil

  # After BusReady rather than first: btattach needs no bus, and ahead of
  # dbus-daemon its exit would also restart the bus HA Core and apps bind.
  defp uart_attach_children(opts) do
    case Keyword.get(opts, :uart_attach) do
      nil -> []
      attach -> [uart_attach_child(attach, opts)]
    end
  end

  defp uart_attach_child(attach, opts) do
    Supervisor.child_spec(
      {MuonTrap.Daemon,
       [
         Keyword.get(opts, :btattach_path, @default_btattach),
         btattach_args(attach),
         [
           wait_for: fn -> await_uart(attach, opts) end,
           stderr_to_stdout: true,
           log_output: :info,
           log_prefix: "btattach: "
         ]
       ]},
      id: :bt_uart_attach
    )
  end

  defp btattach_args(attach) do
    flow =
      case Keyword.fetch!(attach, :flow_control) do
        true -> []
        false -> ["-N"]
      end

    ["-B", Keyword.fetch!(attach, :tty)] ++
      flow ++
      [
        "-P",
        Keyword.fetch!(attach, :protocol),
        "-S",
        Integer.to_string(Keyword.fetch!(attach, :speed))
      ]
  end

  # Runs in MuonTrap's wait process, which therefore owns the subscription.
  # Subscribing before the read means a transition between the two still
  # arrives as a message. The settle runs on every launch, relaunches
  # included, which is what bounds the restart rate.
  defp await_uart(attach, opts) do
    ifname = Keyword.fetch!(attach, :wait_for_interface)

    Keyword.get(opts, :subscribe_present, &subscribe_present/1).(ifname)

    unless Keyword.get(opts, :present?, &present?/1).(ifname) do
      receive do
        {VintageNet, ["interface", ^ifname, "present"], _old, true, _meta} -> :ok
      end
    end

    Process.sleep(Keyword.get(attach, :settle_ms, @uart_settle_ms))
  end

  # vintage_net is target-only (see Vagus.Improv for the pattern).
  if Mix.target() == :host do
    defp subscribe_present(_ifname), do: :ok
    defp present?(_ifname), do: false
  else
    defp subscribe_present(ifname), do: VintageNet.subscribe(["interface", ifname, "present"])
    defp present?(ifname), do: VintageNet.get(["interface", ifname, "present"]) == true
  end

  @doc """
  Stops the whole stack (see the moduledoc) and returns once both daemons'
  OS processes have exited, so the caller can hand `hci0` on immediately.
  `:ok` when already stopped, whatever apps run, once no daemon this VM
  started is left (a retry after `:still_running` waits again); otherwise
  `{:error, {:in_use, slugs}}` while an app other than the orchestrator
  has `host_dbus: true` and is starting, started, unanswering, mid-operation,
  or in any other state with its container still up — the orchestrator must stop those
  (upstream's Matter Server and Terminal & SSH both set it) before taking
  Bluetooth. The orchestrator itself is exempt: its bind is a convenience,
  it does not need the host bluetoothd. The refusal is not mirrored on app
  start. `{:error, {:still_running, id}}` when a daemon outlives the wait.

  Opts: `:server`, `:apps_fun` (default `Vagus.App.list/0`),
  `:socket_path` (default `Bluez.socket_path/0`), `:os_pid_fun` (default
  `MuonTrap.Daemon.os_pid/1`), `:proc_alive_fun`, `:live_daemons_fun`
  (default: this VM's descendant `dbus-daemon`/`bluetoothd` processes),
  `:os_exit_timeout_ms`, `:lock_retries`. `{:error, :busy}` while another
  `stop/1` or `start/1` holds the transition.
  """
  @spec stop(keyword()) ::
          :ok
          | {:error,
             :absent
             | :busy
             | {:in_use, [String.t()]}
             | {:apps, term()}
             | {:still_running, atom()}}
  def stop(opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)

    transition(server, opts, fn ->
      case stack(server) do
        # A stop whose wait timed out has already terminated the Stack, so
        # its retry lands here with the daemon possibly still up.
        {:ok, :undefined} -> settle(opts)
        {:ok, state} -> stop_running(server, state, opts)
        error -> error
      end
    end)
  end

  # The parent supervisor serialises terminate_child and restart_child, not
  # the OS-exit wait and socket removal around them: unlocked, a start/1
  # landing in that wait brings up a new dbus-daemon whose socket the stop
  # then unlinks.
  defp transition(server, opts, fun) do
    lock = {{__MODULE__, server}, self()}

    case :global.trans(lock, fun, [node()], Keyword.get(opts, :lock_retries, @lock_retries)) do
      :aborted -> {:error, :busy}
      result -> result
    end
  end

  defp stop_running(server, state, opts) do
    with :ok <- refuse_in_use(Keyword.get(opts, :apps_fun, &Vagus.App.list/0)) do
      # Read before terminating: once the Daemon GenServers are gone nothing
      # on the BEAM side still knows the OS pids.
      os_pids = os_pids(state, Keyword.get(opts, :os_pid_fun, &MuonTrap.Daemon.os_pid/1))

      with :ok <- terminate(server),
           :ok <- await_exit(os_pids, opts) do
        remove_socket(opts)
      end
    end
  end

  defp settle(opts) do
    live = Keyword.get(opts, :live_daemons_fun, &live_daemons/0)

    with :ok <- await(live, deadline(opts)), do: remove_socket(opts)
  end

  # The socket path is Bluez's constant unless a test injects one; nothing
  # request-derived reaches it.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_socket(opts) do
    _ = File.rm(Keyword.get(opts, :socket_path, Bluez.socket_path()))
    :ok
  end

  defp terminate(server) do
    case Supervisor.terminate_child(server, Stack) do
      :ok -> :ok
      {:error, :not_found} -> {:error, :absent}
    end
  catch
    :exit, _ -> {:error, :absent}
  end

  defp os_pids(stack, os_pid_fun) when is_pid(stack) do
    for {id, pid, _type, _mods} <- which_children(stack),
        id in [:dbus_daemon, :bt_uart_attach, :bluetoothd] and is_pid(pid),
        os_pid = safe_os_pid(os_pid_fun, pid),
        is_integer(os_pid),
        do: {id, os_pid}
  end

  defp os_pids(_restarting, _os_pid_fun), do: []

  defp which_children(sup) do
    Supervisor.which_children(sup)
  catch
    :exit, _ -> []
  end

  # A daemon exiting between which_children and the call has no OS pid
  # left to wait for.
  defp safe_os_pid(fun, pid) do
    fun.(pid)
  catch
    :exit, _ -> nil
  end

  # The pid is the muontrap wrapper's, which exits only after reaping its
  # daemon, so its /proc entry vanishing means the daemon is gone too.
  defp await_exit(os_pids, opts) do
    alive? = Keyword.get(opts, :proc_alive_fun, &proc_alive?/1)
    await(fn -> for {id, os_pid} <- os_pids, alive?.(os_pid), do: id end, deadline(opts))
  end

  defp deadline(opts),
    do:
      System.monotonic_time(:millisecond) +
        Keyword.get(opts, :os_exit_timeout_ms, @os_exit_timeout_ms)

  defp await(live_fun, deadline) do
    case live_fun.() do
      [] ->
        :ok

      [id | _] ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error, {:still_running, id}}
        else
          Process.sleep(@os_exit_poll_ms)
          await(live_fun, deadline)
        end
    end
  end

  # An OS pid read from the port, never request-derived.
  # sobelow_skip ["Traversal.FileModule"]
  defp proc_alive?(os_pid), do: File.exists?("/proc/#{os_pid}")

  # Once the Stack is gone nothing on the BEAM side holds the daemons' pids,
  # so the retry looks in /proc. Ancestry, not the name alone: a worker's
  # bluetoothd in a rootful podman container is just as visible here, and
  # is exactly the one that must keep running.
  defp live_daemons do
    beam = String.to_integer(System.pid())

    for entry <- ls_proc(),
        {os_pid, ""} <- [Integer.parse(entry)],
        id = Map.get(@daemon_comms, read_comm(os_pid)),
        id != nil and descends_from?(os_pid, beam, 16),
        do: id
  end

  defp ls_proc do
    case File.ls("/proc") do
      {:ok, entries} -> entries
      {:error, _} -> []
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_comm(os_pid) do
    case File.read("/proc/#{os_pid}/comm") do
      {:ok, comm} -> String.trim_trailing(comm)
      {:error, _} -> nil
    end
  end

  # The depth bound only stops a walk the /proc snapshot made cyclic; the
  # real chain is daemon -> muontrap -> erl_child_setup -> beam.
  defp descends_from?(_os_pid, _beam, 0), do: false

  defp descends_from?(os_pid, beam, depth) do
    case ppid(os_pid) do
      ^beam -> true
      ppid when is_integer(ppid) and ppid > 1 -> descends_from?(ppid, beam, depth - 1)
      _init_or_gone -> false
    end
  end

  # comm may itself hold spaces or parentheses, so fields count from the last ")".
  # sobelow_skip ["Traversal.FileModule"]
  defp ppid(os_pid) do
    with {:ok, stat} <- File.read("/proc/#{os_pid}/stat"),
         [_state, ppid | _] <- stat |> String.split(")") |> List.last() |> String.split(),
         {ppid, ""} <- Integer.parse(ppid) do
      ppid
    else
      _ -> nil
    end
  end

  @doc """
  Starts the stack again in boot order, the Improv tail included. `:ok`
  when already running; `{:error, :busy}` while the supervisor is retrying
  a failed restart of it or while a `stop/1` holds the transition;
  `{:error, {:still_running, id}}` while a daemon a timed-out `stop/1` left
  behind has not exited, since its replacement would contend for the bus
  and the adapter.

  Opts: `:server`, `:lock_retries`, and `stop/1`'s `:socket_path`,
  `:live_daemons_fun`, `:os_exit_timeout_ms`.
  """
  @spec start(keyword()) ::
          :ok | {:error, :absent | :busy | {:still_running, atom()} | term()}
  def start(opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)

    transition(server, opts, fn ->
      case stack(server) do
        {:ok, :undefined} -> with :ok <- settle(opts), do: restart(server)
        {:ok, _running_or_restarting} -> restart(server)
        error -> error
      end
    end)
  end

  defp restart(server) do
    case Supervisor.restart_child(server, Stack) do
      {:ok, _pid} -> :ok
      {:ok, _pid, _info} -> :ok
      {:error, :running} -> :ok
      {:error, :restarting} -> {:error, :busy}
      {:error, :not_found} -> {:error, :absent}
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, _ -> {:error, :absent}
  end

  @doc """
  `:running` also while the supervisor is retrying a failed restart;
  `:absent` when `start_link/1` returned `:ignore` (or the tree is down).
  """
  @spec status(keyword()) :: :running | :stopped | :absent
  def status(opts \\ []) do
    case stack(Keyword.get(opts, :server, __MODULE__)) do
      {:ok, :undefined} -> :stopped
      {:ok, _pid_or_restarting} -> :running
      {:error, :absent} -> :absent
    end
  end

  defp stack(server) do
    case List.keyfind(Supervisor.which_children(server), Stack, 0) do
      {Stack, state, _type, _mods} -> {:ok, state}
      nil -> {:error, :absent}
    end
  catch
    :exit, _ -> {:error, :absent}
  end

  defp refuse_in_use(apps_fun) do
    with {:ok, apps} <- list_apps(apps_fun) do
      slugs =
        for %{config: %{slug: slug, host_dbus: true}, state: state} = app <- apps,
            state in @in_use_states or Map.get(app, :alive?, false) or
              Map.get(app, :busy) != nil,
            not Vagus.App.orchestrator?(slug),
            do: slug

      if slugs == [], do: :ok, else: {:error, {:in_use, Enum.sort(slugs)}}
    end
  end

  # The listing calls every app's process; a failure there is the caller's
  # answer, not a crash in the erpc handler.
  defp list_apps(apps_fun) do
    {:ok, apps_fun.()}
  rescue
    error -> {:error, {:apps, error}}
  catch
    :exit, reason -> {:error, {:apps, reason}}
  end
end
