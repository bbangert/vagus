defmodule Vagus.App.Orchestrator do
  @moduledoc """
  Brings the apps and Core up at boot and down at shutdown, in upstream's
  stage order. It holds only the sequence in flight; the sequence runs in a
  task. Every step is idempotent, so a boot task that crashes stops this
  process, and its supervisor's restart simply boots again.

  Its start sweeps the staging an interrupted backup or restore left
  (`Vagus.App.Units.sweep/0`, once per VM and only when it boots), imports
  the apps an older Vagus recorded (`Vagus.App.File`) and ensures a process
  per saved app, whether or not it then boots.

  Boot:

    1. each native one of `default_apps` is installed if missing, in order,
       and on that fresh install recorded as wanted started; a container one
       is installed once the gates are behind, since its install pulls an
       image, in a unit that is spawned and never awaited, which starts it
       once installed. A native one that fails is logged and tried again next
       boot; a container one is retried in this boot, with a doubling backoff
       (`install_retry_min` up to `install_retry_max`), until it installs or a
       shutdown begins.
       Any installed admin panel is then brought to the firmware's version,
       whether or not it is a default app;
    2. the `tree` gate, then native apps get their boot rule: they need no
       engine, so an offline boot still brings the broker up;
    3. the `engine`, `network` and `api` gates (`Vagus.App.Gates`), each
       retried until it passes or its tries run out, then carried past; in
       the agent-dev-board flavor `dist` sits between `network` (its node
       name carries the LAN address) and `api`, so the orchestrator app finds
       the session exported when its stage comes. A gate answering
       `{:fatal, reason}` halts the boot there, logged, and so does `dist`
       running out of tries: the flavor is no use without it. A missing LAN
       address does not count as a try: it is waited out until one exists,
       however long WiFi provisioning takes. A halted boot starts nothing
       more, and sends no `startup: complete`. After `api`,
       each installed one of `retired_apps` (apps the firmware does not
       ship) is uninstalled, container and data dir included; one that fails
       is logged and tried again next boot;
    4. the stages, each awaited up to its budget, then carried past:

       | config `startup`      | stage         |
       | --------------------- | ------------- |
       | `initialize`          | `initialize`  |
       | `system`              | `system`      |
       | `services`            | `services`    |
       | (Home Assistant Core) | `core`        |
       | `application`, `once` | `application` |

       each app is sent `boot_start` with whether its container runs, from
       one listing taken after the `engine` gate (`:unknown` if it fails),
       and applies its own boot rule (`Vagus.App.Policy.boot/2`); `once`
       apps are not awaited; the `core` stage is skipped outright in the
       agent-dev-board flavor (`Vagus.Flavor`);
    5. `supervisor_update` with `startup: complete`, which Core takes as the
       Supervisor having finished starting.

  Apps also wait for the host's primary interface (`Vagus.App.Gates.primary/0`),
  as they did when balena's daemon waited for the internet: some read it
  once at start and exit for good without one. Core does not, so it comes
  up from local images with no network. If there is none when the first
  app stage comes, every app stage is put off, in order, until after Core,
  and run once the interface appears or `primary_timeout` has passed; the
  update in 5. follows them. Starts outside boot never wait.

  A shutdown pre-empts a boot only at a step boundary: before a gate or a
  stage, or while a gate waits out its interval. A unit in flight is never
  killed: Core's start may be midway through stop, remove, create and start,
  and a killed one leaves Core absent until the next boot creates it. Units
  are bounded on their own (a gate check by `gate_timeout`, a stage by
  `stage_timeout`; a container default app's install is not awaited at all),
  so that is the longest a shutdown waits; a unit still running past its
  stage budget is left to finish beside the stop.

  Shutdown sends `halt` to the `application` stage, then stops Core, then
  halts every earlier stage, each group all at once. Each
  group's containers are first stopped by one engine call
  (`Vagus.App.Units.stop_containers/3`), bounded by the group's budget less
  2 s, and the halts then find them stopped; the group as a whole keeps the
  one budget. A halted app stops its container by name and keeps what it
  wants, so the next boot starts the same apps; it refuses commands until
  `resume`. Core stops by a deadline
  that leaves the earlier group its own bound within the caller's budget.
  Native apps keep running. The stop runs outside this process, so a crash
  here does not cut it short; a restart while `Vagus.Host.Shutdown` is in
  flight does not boot, and answers `shutdown/2` and `resume/1` as after any
  stop. A boot after a stop that did not take the device down resumes each
  halted app in its stage.

  A user's stop of the default broker survives a reboot: it starts only on a
  fresh install or when it is wanted started. With `boot: false` nothing is
  ever given its boot rule. `Vagus.Provisioner`'s first-boot Core start stays
  its own, outside these stages.
  """

  use GenServer

  require Logger

  alias Vagus.App.Units

  @stage_of %{
    "initialize" => :initialize,
    "system" => :system,
    "services" => :services,
    "application" => :application,
    "once" => :application
  }

  @stages for stage <- [:initialize, :system, :services, :core, :application],
              do: {:stage, stage}

  @plan [
          gate: :tree,
          stage: :native,
          gate: :engine,
          gate: :network,
          gate: :api,
          retire: :apps,
          install: :container
        ] ++ @stages
  # After :tree so Vagus is up, before :native so patched modules are in place
  # before any app starts.
  @agent_plan [
                gate: :tree,
                gate: :patches,
                stage: :native,
                gate: :engine,
                gate: :network,
                gate: :dist,
                gate: :api,
                retire: :apps,
                install: :container
              ] ++ @stages

  # Not carried past when their tries run out: the boot is useless without them.
  @required_gates [:dist]

  @defaults [
    boot: false,
    default_apps: [],
    retired_apps: [],
    gate_tries: 60,
    gate_interval: 5_000,
    tree_interval: 250,
    gate_timeout: 10_000,
    stage_timeout: 120_000,
    primary_timeout: 90_000,
    app_stop_timeout: 35_000,
    halt_floor: 2_000,
    stop_margin: 5_000,
    install_retry_min: 5_000,
    install_retry_max: 300_000,
    units: %{}
  ]

  @degraded {{0, 0}, {:error, :not_run}}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  Pre-empts a boot in flight, then stops within `budget_ms`.
  `{{apps_stopped, apps_running}, core_result}`. No call timeout: the
  caller's budget is the deadline.
  """
  @spec shutdown(GenServer.server(), timeout()) ::
          {{non_neg_integer(), non_neg_integer()}, term()}
  def shutdown(server \\ __MODULE__, budget_ms \\ :infinity),
    do: GenServer.call(server, {:shutdown, budget_ms}, :infinity)

  @doc "Boots again after a shutdown that did not take the device down."
  @spec resume(GenServer.server()) :: :ok
  def resume(server \\ __MODULE__), do: GenServer.cast(server, :resume)

  @doc """
  Applies the boot rule to one app whose process (re)started, once boot is
  over; ignored before. Its container is inspected first, so a wanted one
  still running is started again under a token the new process holds.
  """
  @spec up(String.t(), GenServer.server()) :: :ok
  def up(slug, server \\ __MODULE__), do: GenServer.cast(server, {:up, slug})

  @doc """
  Whether a boot sequence has run to its end in this incarnation;
  `Vagus.Patches` waits on it before it calls patches good. A halted or
  cancelled boot does not count.
  """
  @spec complete?(GenServer.server()) :: boolean()
  def complete?(server \\ __MODULE__) do
    # Cheap read for a poller: a stalled orchestrator must not stall Patches.
    GenServer.call(server, :complete?, 1_000)
  catch
    :exit, _reason -> false
  end

  @impl GenServer
  def init(opts) do
    # A crash of the linked boot task arrives as a message, so it can stop
    # this process with a reason of its own.
    Process.flag(:trap_exit, true)

    cfg =
      @defaults
      |> Keyword.merge(Application.get_env(:vagus, __MODULE__, []))
      |> Keyword.merge(opts)

    cfg = cfg |> Map.new() |> Map.update!(:units, &Map.new/1)
    # Before any app process exists and before the API tree (a later sibling
    # of this one) can admit a backup or restore whose staging it would wipe.
    if cfg.boot, do: Map.get(cfg.units, :sweep, &Units.sweep/0).()
    # Here, not in the task, so this tree is not reported started until every
    # app process exists.
    Map.get(cfg.units, :import, &Units.import/0).()
    ensure = Map.get(cfg.units, :ensure, &Units.ensure/1)
    Enum.each(Map.get(cfg.units, :slugs, &Vagus.App.slugs/0).(), ensure)

    state = %{
      phase: :up,
      task: nil,
      waiters: [],
      resume: false,
      deadline: :infinity,
      complete: false,
      epoch: nil,
      cfg: cfg
    }

    {:ok, state, {:continue, :boot}}
  end

  # The rest of the units are resolved here rather than in init/1: they lead
  # into later siblings (DNS, Ingress, the event pusher), and argus counts a
  # function captured in init/1 as one init/1 calls.
  @impl GenServer
  def handle_continue(:boot, %{cfg: %{units: overrides}} = state) do
    units = Units.all()
    gates = Map.merge(units.gates, Map.get(overrides, :gates, %{}))
    state = put_in(state.cfg.units, %{Map.merge(units, overrides) | gates: gates})
    # Restarted mid-shutdown: booting now would restart what is being stopped.
    if state.cfg.units.in_flight?.(),
      do: {:noreply, %{state | phase: :stopping}},
      else: {:noreply, boot(state)}
  end

  @impl GenServer
  def handle_call(:complete?, _from, state), do: {:reply, state.complete, state}

  def handle_call({:shutdown, _budget}, from, %{phase: phase, task: %Task{}} = state)
      when phase in [:stopping, :cancelling],
      do: {:noreply, %{state | waiters: [from | state.waiters]}}

  def handle_call({:shutdown, budget}, from, state) do
    state = %{state | waiters: [from], deadline: deadline(budget)}

    if state.phase == :booting do
      send(state.task.pid, :cancel)
      {:noreply, %{state | phase: :cancelling}}
    else
      {:noreply, begin_stop(state)}
    end
  end

  @impl GenServer
  def handle_cast(:resume, %{phase: :stopping, task: nil} = state), do: {:noreply, boot(state)}

  def handle_cast(:resume, %{phase: phase} = state) when phase in [:stopping, :cancelling],
    do: {:noreply, %{state | resume: true}}

  def handle_cast({:up, slug}, %{phase: :up, cfg: %{boot: true, units: units}} = state) do
    Task.Supervisor.start_child(Vagus.TaskSupervisor, fn ->
      boot_start(slug, units.inspect.(slug), units)
    end)

    {:noreply, state}
  end

  # Another epoch or phase is a boot that is over: a shutdown ends the
  # retries, and the boot after a resume starts its own chain.
  def handle_cast(
        {:default_failed, epoch, slug, attempt, error},
        %{epoch: epoch, phase: phase, cfg: cfg} = state
      )
      when phase in [:booting, :up] do
    delay = backoff(cfg.install_retry_min, cfg.install_retry_max, attempt)

    Logger.warning(
      "Boot: default app #{slug} not installed: #{inspect(error)}; retrying in #{delay} ms"
    )

    Process.send_after(self(), {:retry_default, epoch, slug, attempt + 1}, delay)
    {:noreply, state}
  end

  def handle_cast(_ignored, state), do: {:noreply, state}

  @impl GenServer
  def handle_info({ref, result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    finish(result, %{state | task: nil})
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    state = %{state | task: nil}

    case state.phase do
      :booting ->
        {:stop, {:boot_crashed, reason}, state}

      phase ->
        Logger.error("App #{phase} sequence crashed: #{inspect(reason)}")
        finish(@degraded, state)
    end
  end

  def handle_info(
        {:retry_default, epoch, slug, attempt},
        %{epoch: epoch, phase: phase, cfg: cfg} = state
      )
      when phase in [:booting, :up] do
    unit_cfg = %{units: cfg.units, owner: self(), epoch: epoch}

    Task.Supervisor.start_child(Vagus.TaskSupervisor, fn ->
      install_and_start(slug, attempt, unit_cfg)
    end)

    {:noreply, state}
  end

  def handle_info(_exit_or_late_reply, state), do: {:noreply, state}

  # Attempts are unbounded; the clamp keeps the shifted intermediate small.
  defp backoff(min_ms, max_ms, attempt),
    do: min(min_ms * Bitwise.bsl(1, min(attempt - 1, 32)), max_ms)

  defp finish(_result, %{phase: :cancelling} = state), do: {:noreply, begin_stop(state)}

  defp finish(result, %{phase: :stopping} = state) do
    Enum.each(state.waiters, &GenServer.reply(&1, result))
    state = %{state | waiters: []}
    if state.resume, do: {:noreply, boot(%{state | resume: false})}, else: {:noreply, state}
  end

  defp finish(result, %{phase: :booting} = state),
    do:
      {:noreply,
       %{state | phase: :up, complete: state.complete or result not in [:cancelled, :halted]}}

  defp finish(_result, state), do: {:noreply, %{state | phase: :up}}

  defp deadline(:infinity), do: :infinity
  defp deadline(budget_ms), do: System.monotonic_time(:millisecond) + budget_ms

  defp boot(%{cfg: %{boot: false}} = state), do: %{state | phase: :up}

  defp boot(state) do
    epoch = make_ref()
    cfg = Map.merge(state.cfg, %{owner: self(), epoch: epoch})
    %{state | phase: :booting, epoch: epoch, task: Task.async(fn -> run_boot(cfg) end)}
  end

  # Runs outside this process, so a crash here does not cut the stop short.
  defp begin_stop(%{cfg: cfg, deadline: deadline} = state) do
    task = Task.Supervisor.async_nolink(Vagus.TaskSupervisor, fn -> run_stop(cfg, deadline) end)
    %{state | phase: :stopping, task: task}
  end

  # Classified once: a transient fetch failure on a second look would move a
  # native app past the native stage.
  defp run_boot(cfg) do
    {native, container} = Enum.split_with(cfg.default_apps, cfg.units.builtin_native?)
    Enum.each(native, &install_default(&1, cfg.units))
    # Every installed panel, not only a default one: a flavor that leaves it
    # out of `default_apps` may still have one kept from another.
    Enum.each(cfg.units.slugs.(), cfg.units.follow_firmware)
    cfg = Map.put(cfg, :container_defaults, container)

    plan = if cfg.units.agent?.(), do: @agent_plan, else: @plan

    {running, put_off} =
      Enum.reduce(plan, {:unknown, :undecided}, fn step, {running, put_off} ->
        checkpoint(0)
        put_off = decide(step, put_off, cfg)

        if put_off?(step, put_off),
          do: {running, put_off ++ [step]},
          else: {step(step, running, cfg), put_off}
      end)

    run_put_off(put_off, running, cfg)
    cfg.units.push_complete.()
  catch
    :cancelled -> :cancelled
    :halted -> :halted
  end

  @app_stages [:initialize, :system, :services, :application]

  # Decided once, at the first app stage, so the stages keep their order
  # whichever way it goes.
  defp decide({:stage, stage}, :undecided, cfg) when stage in @app_stages do
    case run_bounded(cfg.units.gates.primary, cfg.gate_timeout) do
      :ok ->
        :run

      failure ->
        Logger.info(
          "Boot: no primary interface yet (#{inspect(failure)}); apps start after Core, " <>
            "once one appears or after #{cfg.primary_timeout} ms"
        )

        []
    end
  end

  defp decide(_step, put_off, _cfg), do: put_off

  defp put_off?({:stage, stage}, put_off) when is_list(put_off), do: stage in @app_stages
  defp put_off?(_step, _put_off), do: false

  defp run_put_off(put_off, running, cfg) when is_list(put_off) and put_off != [] do
    await_primary(cfg, System.monotonic_time(:millisecond) + cfg.primary_timeout)

    # Step boundaries as in the main sequence: a shutdown asked for while
    # Core or an earlier put-off stage ran must not start the next stage.
    Enum.reduce(put_off, running, fn step, running ->
      checkpoint(0)
      step(step, running, cfg)
    end)
  end

  defp run_put_off(_put_off, _running, _cfg), do: :ok

  defp await_primary(cfg, deadline) do
    case run_bounded(cfg.units.gates.primary, cfg.gate_timeout) do
      :ok ->
        Logger.info("Boot: primary interface up; starting apps")

      failure ->
        left = deadline - System.monotonic_time(:millisecond)

        if left <= 0 do
          Logger.warning(
            "Boot: still no primary interface (#{inspect(failure)}); starting apps anyway"
          )
        else
          checkpoint(min(cfg.gate_interval, left))
          await_primary(cfg, deadline)
        end
    end
  end

  # A step boundary: where a shutdown's `:cancel` ends the boot.
  defp checkpoint(wait_ms) do
    receive do
      :cancel -> throw(:cancelled)
    after
      wait_ms -> :ok
    end
  end

  defp install_default(slug, units) do
    case units.install_default.(slug) do
      result when result in [:installed, :present] -> :ok
      error -> Logger.warning("Boot: default app #{slug} not installed: #{inspect(error)}")
    end
  end

  # The stages have run or are running without it, so it starts itself. A
  # failure is the owner's to retry: it knows whether the boot is still current.
  defp install_and_start(slug, attempt, cfg) do
    case install_result(slug, cfg.units) do
      :installed ->
        case cfg.units.start.(slug) do
          {:ok, _started} ->
            Logger.info("Boot: default app #{slug} installed and started")

          failure ->
            Logger.warning(
              "Boot: default app #{slug} installed, not started: #{inspect(failure)}"
            )
        end

      :present ->
        :ok

      error ->
        GenServer.cast(cfg.owner, {:default_failed, cfg.epoch, slug, attempt, error})
    end
  end

  defp install_result(slug, units) do
    units.install_default.(slug)
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # `running` is the engine's one listing of app containers, taken once the
  # engine gate is behind and carried through the stages.
  defp step({:gate, name}, running, cfg) do
    gate(name, Map.fetch!(cfg.units.gates, name), cfg, 1)
    if name == :engine, do: listing(cfg), else: running
  end

  # After the engine gate, so the container goes with the app; after the API
  # gate, so a slow uninstall does not hold the API back; before the stages:
  # with its builtin spec gone, a retired app would start as an ordinary
  # bridged app.
  defp step({:retire, :apps}, running, cfg) do
    Enum.each(cfg.retired_apps, fn slug ->
      case run_bounded(fn -> cfg.units.retire.(slug) end, cfg.stage_timeout) do
        :ok ->
          Logger.info("Boot: retired app #{slug} uninstalled")

        :absent ->
          :ok

        failure ->
          Logger.warning(
            "Boot: retired app #{slug} not uninstalled (#{inspect(failure)}); the next boot retries"
          )
      end
    end)

    running
  end

  # Not awaited: the pull can take minutes, and nothing after it needs the
  # app. A shutdown does not wait on it either. An app mid-install has no
  # saved file, so the stop does not list it and its pull runs on beside the
  # stop; its start is refused once the shutdown is in flight.
  defp step({:install, :container}, running, cfg) do
    Enum.each(cfg.container_defaults, fn slug ->
      spawn_unit(fn -> install_and_start(slug, 1, cfg) end)
    end)

    running
  end

  # Not gated on whether a Core is installed: a board converted to the
  # agent-dev-board flavor keeps the Core it had, and must not start it at
  # boot. The Core HTTP routes are unguarded, so a deliberate call can still
  # start it.
  defp step({:stage, :core}, running, cfg) do
    if cfg.units.agent?.(),
      do: Logger.info("Boot: Core stage skipped (agent-dev-board flavor)"),
      else: core_stage(cfg)

    running
  end

  defp step({:stage, stage}, running, %{units: units} = cfg) do
    {once, awaited} =
      units.list.()
      |> Enum.filter(&in_stage?(&1, stage, units))
      |> Enum.split_with(&(&1.config.startup == "once"))

    start = fn slug -> spawn_unit(fn -> boot_start(slug, running?(running, slug), units) end) end
    Enum.each(once, &start.(&1.config.slug))
    tasks = for %{config: %{slug: slug}} <- awaited, do: {slug, start.(slug)}
    await(stage, tasks, cfg)
    running
  end

  defp core_stage(cfg) do
    task = spawn_unit(fn -> ready("Core", cfg.units.core_start.(cfg.stage_timeout)) end)
    await(:core, [{"core", task}], cfg)
  end

  defp listing(cfg) do
    case run_bounded(cfg.units.running, cfg.gate_timeout) do
      {:ok, %MapSet{} = running} ->
        running

      failure ->
        Logger.warning("Boot: app containers not listed (#{inspect(failure)}); none demoted")
        :unknown
    end
  end

  defp running?(:unknown, _slug), do: :unknown
  defp running?(running, slug), do: MapSet.member?(running, slug)

  defp in_stage?(entry, :native, units), do: units.native?.(entry)
  defp in_stage?(entry, stage, _units), do: Map.get(@stage_of, entry.config.startup) == stage

  defp gate(name, check, cfg, tries, waited \\ 0) do
    case run_bounded(check, cfg.gate_timeout) do
      :ok ->
        Logger.info("Boot: gate #{name} passed")

      {:fatal, reason} ->
        halt_boot(name, reason)

      # The tries bound a bring-up; a missing address is a wait that lasts until
      # one exists, with no bound when a person has to provision WiFi.
      {:error, :no_address} = failure when name in @required_gates ->
        message = "Boot: gate #{name} waiting for a LAN address (#{inspect(failure)})"

        cond do
          waited == 0 -> Logger.info(message)
          rem(waited, cfg.gate_tries) == 0 -> Logger.warning(message)
          true -> :ok
        end

        checkpoint(cfg.gate_interval)
        gate(name, check, cfg, 1, waited + 1)

      failure when tries >= cfg.gate_tries and name in @required_gates ->
        Logger.warning("Boot: gate #{name} failing after #{tries} tries (#{inspect(failure)})")
        halt_boot(name, {name, :tries_exhausted})

      failure when tries >= cfg.gate_tries ->
        Logger.warning(
          "Boot: gate #{name} failing after #{tries} tries (#{inspect(failure)}); carrying on"
        )

      failure ->
        if tries == 1, do: Logger.info("Boot: waiting on gate #{name} (#{inspect(failure)})")
        checkpoint(if name == :tree, do: cfg.tree_interval, else: cfg.gate_interval)
        gate(name, check, cfg, tries + 1, waited)
    end
  end

  defp halt_boot(name, reason) do
    Logger.error("Boot: gate #{name} failed (#{inspect(reason)}); boot halted")
    throw(:halted)
  end

  # The kill is the bound. Every gate tolerates it: `dist`, the one that
  # writes, does its bring-up in a process of its own (`Vagus.Dist.enable/1`).
  defp run_bounded(fun, timeout) do
    task = spawn_unit(fun)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      # Killed from outside, which `spawn_unit/1`'s catch cannot see.
      {:exit, reason} -> {:error, {:exit, reason}}
      nil -> {:error, :timeout}
    end
  end

  # Unlinked, so nothing that ends the sequence kills a unit midway. A raise
  # is this unit's result, not a crash of the sequence.
  defp spawn_unit(fun) do
    Task.Supervisor.async_nolink(Vagus.TaskSupervisor, fn ->
      try do
        fun.()
      rescue
        exception -> {:error, exception}
      catch
        kind, reason -> {:error, {kind, reason}}
      end
    end)
  end

  defp await(stage, tasks, cfg) do
    results = Task.yield_many(Enum.map(tasks, &elem(&1, 1)), cfg.stage_timeout)

    outcomes =
      Enum.zip_with(tasks, results, fn {slug, _}, {_, result} -> {slug, outcome(result)} end)

    cfg.units.report.(stage, outcomes)
  end

  defp outcome({:ok, outcome}) when outcome in [:ready, :failed], do: outcome
  defp outcome(nil), do: :pending
  defp outcome(_crashed), do: :failed

  defp boot_start(slug, running?, units), do: ready(slug, units.boot_start.(slug, running?))

  defp ready(_name, :ok), do: :ready

  defp ready(name, failure) do
    Logger.warning("Boot: #{name} did not start: #{inspect(failure)}")
    :failed
  end

  defp run_stop(%{units: units} = cfg, deadline) do
    {apps, earlier} =
      units
      |> stoppable()
      |> Enum.split_with(&(Map.get(@stage_of, &1.config.startup) == :application))

    {apps_ok, apps_total} = stop_all(apps, cfg)
    core = stop_core(units, core_budget(deadline, cfg))
    {earlier_ok, earlier_total} = stop_all(earlier, cfg)
    {{apps_ok + earlier_ok, apps_total + earlier_total}, core}
  end

  # A listing that fails must still let Core stop.
  defp stoppable(units) do
    Enum.reject(units.list.(), units.native?)
  rescue
    exception -> unlisted(exception)
  catch
    kind, reason -> unlisted({kind, reason})
  end

  defp unlisted(reason) do
    Logger.warning("Shutdown: could not list apps, stopping Core only: #{inspect(reason)}")
    []
  end

  # What is left of the budget once the earlier group's bound is set aside.
  defp core_budget(:infinity, _cfg), do: :infinity

  defp core_budget(deadline, cfg) do
    left = deadline - System.monotonic_time(:millisecond)
    max(left - cfg.app_stop_timeout - cfg.stop_margin, 0)
  end

  # Past its deadline Core is left stopping: the earlier group must still
  # get its stop before the caller's budget runs out.
  defp stop_core(units, budget_ms) do
    task = spawn_unit(fn -> units.core_stop.(budget_ms) end)

    case Task.yield(task, budget_ms) do
      {:ok, result} ->
        result

      {:exit, reason} ->
        {:error, {:exit, reason}}

      nil ->
        Logger.warning("Shutdown: Core still stopping at its deadline; stopping the earlier apps")
        {:error, :timeout}
    end
  end

  defp stop_all(entries, cfg) do
    slugs = for %{config: %{slug: slug}} <- entries, do: slug
    opts = [timeout: halt_budget(slugs, cfg), on_timeout: :kill_task]
    tasks = for slug <- slugs, do: {slug, spawn_unit(fn -> cfg.units.halt.(slug) end)}

    results = Task.yield_many(Enum.map(tasks, &elem(&1, 1)), opts)

    Enum.zip_with(tasks, results, fn {slug, _}, {_, result} ->
      result == {:ok, :ok} || Logger.warning("Shutdown: #{slug} halt failed: #{inspect(result)}")
    end)
    |> Enum.count(&(&1 == true))
    |> then(&{&1, length(tasks)})
  end

  # What the halts get once the group's containers are stopped together:
  # the rest of the group's budget, never under the floor. A stop still
  # running at its bound is killed and the halts stop what it left.
  defp halt_budget([], cfg), do: cfg.app_stop_timeout

  defp halt_budget(slugs, cfg) do
    started = System.monotonic_time(:millisecond)
    budget = max(cfg.app_stop_timeout - cfg.halt_floor, 0)
    run_bounded(fn -> cfg.units.stop_containers.(slugs, budget) end, budget)
    elapsed = System.monotonic_time(:millisecond) - started
    max(cfg.app_stop_timeout - elapsed, cfg.halt_floor)
  end
end
