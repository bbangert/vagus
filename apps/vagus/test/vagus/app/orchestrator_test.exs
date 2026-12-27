defmodule Vagus.App.OrchestratorTest do
  # Every unit is injected and reports to the test process, so nothing here
  # starts an app, touches the engine or reaches Core.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import Vagus.AppFixtures, only: [app_config: 2]

  alias Vagus.App.{CoreUnit, Orchestrator}

  @moduletag :capture_log

  defp app(slug, startup, attrs \\ []) do
    config = app_config(slug, %{"startup" => startup})
    Map.merge(%{state: :stopped, config: config, native: false}, Map.new(attrs))
  end

  defp gate(test_pid, name), do: fn -> send(test_pid, {:gate, name}) && :ok end

  defp units(test_pid, apps, overrides) do
    report = fn what, slug -> send(test_pid, {what, slug}) && :ok end

    Map.merge(
      %{
        import: fn -> :ok end,
        sweep: fn -> :ok end,
        slugs: fn -> Agent.get(apps, &Enum.map(&1, fn a -> a.config.slug end)) end,
        list: fn -> Agent.get(apps, & &1) end,
        install_default: fn _slug -> :present end,
        retire: fn _slug -> :absent end,
        builtin_native?: &(&1 == "core_mqtt"),
        native?: & &1.native,
        boot_start: fn slug, _running? -> report.(:boot_start, slug) end,
        start: fn slug -> send(test_pid, {:start, slug}) && {:ok, %{slug: slug}} end,
        running: fn -> {:ok, MapSet.new()} end,
        inspect: fn _slug -> false end,
        halt: &report.(:halt, &1),
        ensure: fn _slug -> :ok end,
        in_flight?: fn -> false end,
        agent?: fn -> false end,
        core_start: fn _deadline -> send(test_pid, :core_start) && :ok end,
        core_stop: fn _deadline -> send(test_pid, :core_stop) && :ok end,
        stop_containers: fn _slugs, _budget -> {:ok, [], []} end,
        gates:
          Map.new([:tree, :patches, :engine, :network, :dist, :api], &{&1, gate(test_pid, &1)}),
        report: fn stage, outcomes -> send(test_pid, {:report, stage, outcomes}) end,
        push_complete: fn -> send(test_pid, :complete) end
      },
      overrides
    )
  end

  defp start_orchestrator(apps, overrides \\ %{}, opts \\ []) do
    {:ok, store} = Agent.start_link(fn -> apps end)
    name = :"orchestrator_#{System.unique_integer([:positive])}"

    defaults = [
      name: name,
      boot: true,
      gate_interval: 0,
      gate_tries: 3,
      stage_timeout: 1_000,
      units: units(self(), store, overrides)
    ]

    start_supervised!({Orchestrator, Keyword.merge(defaults, opts)})
    name
  end

  defp collect_until(last, acc \\ []) do
    receive do
      ^last -> Enum.reverse([last | acc])
      message -> collect_until(last, [message | acc])
    after
      1_000 -> flunk("never saw #{inspect(last)}; got #{inspect(Enum.reverse(acc))}")
    end
  end

  # A stage starts its units as concurrent tasks, so the `:boot_start`s of
  # one stage arrive in no fixed order; sort each run of them so the
  # assertion pins the stage order, not the scheduler's.
  defp sort_start_runs(messages) do
    messages
    |> Enum.chunk_by(&match?({:boot_start, _}, &1))
    |> Enum.flat_map(fn
      [{:boot_start, _} | _] = run -> Enum.sort(run)
      other -> other
    end)
  end

  # The boot task's reply reaches the orchestrator before the task exits, so
  # once the task is down the orchestrator has seen the end of the boot.
  defp await_boot(name) do
    with %{task: %Task{pid: pid}} <- :sys.get_state(name) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 5_000
    end

    :sys.get_state(name)
  end

  # Units run unlinked, so a blocked one is released when the test ends.
  defp blocking(test_pid, tag) do
    fn ->
      send(test_pid, {tag, self()})
      ref = Process.monitor(test_pid)

      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      end
    end
  end

  # Blocks until the test sends `:release`, then answers `result`.
  defp held(test_pid, tag, result \\ :ok) do
    fn ->
      send(test_pid, {tag, self()})

      receive do
        :release -> send(test_pid, {tag, :returned}) && result
      end
    end
  end

  defp flush_messages do
    receive do
      _message -> flush_messages()
    after
      0 -> :ok
    end
  end

  defp await_phase(name, phase, tries \\ 1_000) do
    case :sys.get_state(name) do
      %{phase: ^phase} = state -> state
      _other when tries > 0 -> await_phase(name, phase, tries - 1)
      other -> flunk("never reached #{phase}: #{inspect(other)}")
    end
  end

  # Everything the test process received up to now, in order.
  defp drain do
    marker = make_ref()
    send(self(), marker)
    collect_until(marker) |> List.delete_at(-1)
  end

  test "boot runs gates and stages in order, natives before the engine, the push last" do
    apps = [
      app("app", "application"),
      app("svc", "services"),
      app("sys", "system"),
      app("init", "initialize"),
      app("broker", "services", native: true)
    ]

    name = start_orchestrator(apps)

    assert sort_start_runs(collect_until(:complete)) == [
             {:gate, :tree},
             {:boot_start, "broker"},
             {:report, :native, [{"broker", :ready}]},
             {:gate, :engine},
             {:gate, :network},
             {:gate, :api},
             {:boot_start, "init"},
             {:report, :initialize, [{"init", :ready}]},
             {:boot_start, "sys"},
             {:report, :system, [{"sys", :ready}]},
             {:boot_start, "broker"},
             {:boot_start, "svc"},
             {:report, :services, [{"svc", :ready}, {"broker", :ready}]},
             :core_start,
             {:report, :core, [{"core", :ready}]},
             {:boot_start, "app"},
             {:report, :application, [{"app", :ready}]},
             :complete
           ]

    assert %{phase: :up, task: nil} = await_boot(name)
  end

  test "an app whose start fails is reported failed and boot carries on" do
    start_orchestrator([app("a", "application")], %{
      boot_start: fn _slug, _running? -> {:error, :no_image} end
    })

    messages = collect_until(:complete)
    assert {:report, :application, [{"a", :failed}]} in messages
  end

  test "a once app is started but not awaited, and a straggler is reported pending" do
    test_pid = self()

    start = fn
      "once", _running? -> blocking(test_pid, :once_started).()
      "slow", _running? -> blocking(test_pid, :slow_started).()
    end

    start_orchestrator([app("once", "once"), app("slow", "services")], %{boot_start: start},
      stage_timeout: 50
    )

    messages = collect_until(:complete)
    assert {:report, :services, [{"slow", :pending}]} in messages
    assert {:report, :application, []} in messages

    # The unwaited start may land on either side of the push.
    unless Enum.any?(messages, &match?({:once_started, _pid}, &1)),
      do: assert_receive({:once_started, _pid}, 5_000)
  end

  describe "whether a container runs" do
    defp report_running(test_pid),
      do: fn slug, running? -> send(test_pid, {:boot_start, slug, running?}) && :ok end

    test "is listed once after the engine gate, and each stage's apps are told theirs" do
      test_pid = self()

      running = fn ->
        send(test_pid, :listed)
        {:ok, MapSet.new(["app"])}
      end

      apps = [
        app("app", "application"),
        app("svc", "services"),
        app("broker", "services", native: true)
      ]

      start_orchestrator(apps, %{boot_start: report_running(test_pid), running: running})
      messages = collect_until(:complete)

      assert [:listed] == Enum.filter(messages, &(&1 == :listed))

      assert Enum.find_index(messages, &(&1 == :listed)) >
               Enum.find_index(messages, &(&1 == {:gate, :engine}))

      assert {:boot_start, "broker", :unknown} in messages
      assert {:boot_start, "app", true} in messages
      assert {:boot_start, "svc", false} in messages
    end

    test "a listing that fails tells every app :unknown" do
      running = fn -> {:error, :engine_down} end

      start_orchestrator([app("app", "application")], %{
        boot_start: report_running(self()),
        running: running
      })

      assert {:boot_start, "app", :unknown} in collect_until(:complete)
    end

    test "a process that restarted has its own container inspected before its boot rule" do
      test_pid = self()

      inspect = fn slug ->
        send(test_pid, {:inspected, slug})
        true
      end

      name =
        start_orchestrator([], %{boot_start: report_running(test_pid), inspect: inspect})

      assert %{phase: :up} = await_boot(name)
      Orchestrator.up("late", name)
      assert_receive {:inspected, "late"}, 5_000
      assert_receive {:boot_start, "late", true}, 5_000
    end
  end

  test "a gate that fails is retried until it passes" do
    test_pid = self()
    counter = :counters.new(1, [])

    engine = fn ->
      :counters.add(counter, 1, 1)
      send(test_pid, {:gate, :engine})
      if :counters.get(counter, 1) < 3, do: {:error, :down}, else: :ok
    end

    log =
      capture_log(fn ->
        start_orchestrator([], %{
          gates:
            Map.new([:tree, :network, :api], &{&1, gate(test_pid, &1)})
            |> Map.put(:engine, engine)
        })

        messages = collect_until(:complete)
        assert Enum.count(messages, &(&1 == {:gate, :engine})) == 3
        assert {:gate, :api} in messages
      end)

    assert log =~ "waiting on gate engine"
    assert log =~ "gate engine passed"
  end

  test "a gate that never passes is carried past after its tries, a hung one bounded by its timeout" do
    test_pid = self()

    api = fn ->
      send(test_pid, {:gate, :api})

      receive do
      end
    end

    gates = Map.new([:tree, :engine, :network], &{&1, gate(test_pid, &1)}) |> Map.put(:api, api)

    log =
      capture_log(fn ->
        start_orchestrator([app("a", "application")], %{gates: gates},
          gate_tries: 2,
          gate_timeout: 10
        )

        messages = collect_until(:complete)
        assert Enum.count(messages, &(&1 == {:gate, :api})) == 2
        assert {:boot_start, "a"} in messages
      end)

    assert log =~ "gate api failing after 2 tries"
  end

  describe "apps and the primary interface" do
    # Answers :no_primary for the first `fails` checks, then :ok.
    defp primary_after(test_pid, fails) do
      counter = :counters.new(1, [])

      fn ->
        :counters.add(counter, 1, 1)
        send(test_pid, {:gate, :primary})
        if :counters.get(counter, 1) <= fails, do: {:error, :no_primary}, else: :ok
      end
    end

    defp with_primary(test_pid, primary),
      do:
        Map.new([:tree, :engine, :network, :api], &{&1, gate(test_pid, &1)})
        |> Map.put(:primary, primary)

    test "with none at the first app stage, Core starts and the apps wait for one, in stage order" do
      apps = [app("s", "services"), app("i", "initialize"), app("a", "application")]

      log =
        capture_log(fn ->
          start_orchestrator(apps, %{gates: with_primary(self(), primary_after(self(), 3))})
          messages = collect_until(:complete)

          starts = for {:boot_start, slug} <- messages, do: slug
          assert starts == ["i", "s", "a"]

          core = Enum.find_index(messages, &(&1 == :core_start))

          primary_up =
            messages
            |> Enum.with_index()
            |> Enum.filter(&(elem(&1, 0) == {:gate, :primary}))
            |> List.last()
            |> elem(1)

          first_app = Enum.find_index(messages, &match?({:boot_start, _}, &1))

          assert Enum.count(messages, &(&1 == {:gate, :primary})) == 4
          assert core < primary_up and primary_up < first_app
        end)

      assert log =~ "no primary interface yet"
      assert log =~ "primary interface up"
    end

    test "with one at the first app stage, apps start in their stages ahead of Core" do
      start_orchestrator([app("s", "services")], %{
        gates: with_primary(self(), primary_after(self(), 0))
      })

      messages = collect_until(:complete)

      assert Enum.find_index(messages, &(&1 == {:boot_start, "s"})) <
               Enum.find_index(messages, &(&1 == :core_start))

      assert Enum.count(messages, &(&1 == {:gate, :primary})) == 1
    end

    test "after the bound the apps start anyway, with a warning" do
      log =
        capture_log(fn ->
          start_orchestrator(
            [app("s", "services")],
            %{gates: with_primary(self(), primary_after(self(), 1_000_000))},
            gate_interval: 10,
            primary_timeout: 50
          )

          messages = collect_until(:complete)
          assert {:boot_start, "s"} in messages
        end)

      assert log =~ "still no primary interface"
    end

    test "a shutdown during a put-off stage starts no later stage" do
      test_pid = self()

      start = fn
        "init", _running? -> held(test_pid, :init).()
        slug, _running? -> send(test_pid, {:boot_start, slug}) && :ok
      end

      apps = [app("init", "initialize"), app("app", "application")]

      capture_log(fn ->
        name =
          start_orchestrator(
            apps,
            %{boot_start: start, gates: with_primary(test_pid, primary_after(test_pid, 1))},
            stage_timeout: 60_000
          )

        assert_receive {:init, unit}, 5_000
        assert_received :core_start
        %{task: %Task{pid: boot}} = :sys.get_state(name)
        boot_ref = Process.monitor(boot)

        shutdown = Task.async(fn -> Orchestrator.shutdown(name) end)
        await_phase(name, :cancelling)
        send(unit, :release)

        Task.await(shutdown)
        assert_receive {:DOWN, ^boot_ref, :process, ^boot, :normal}, 5_000
        messages = drain()
        refute {:boot_start, "app"} in messages
        refute :complete in messages
      end)
    end

    test "Core is not held while the apps wait" do
      capture_log(fn ->
        start_orchestrator(
          [app("s", "services")],
          %{gates: with_primary(self(), primary_after(self(), 1_000_000))},
          gate_interval: 10,
          primary_timeout: 60_000
        )

        assert_receive :core_start, 1_000
        refute_receive {:boot_start, _}, 200
      end)
    end
  end

  test "a fresh default app is recorded wanted and started before the engine gate" do
    test_pid = self()
    broker = app("core_mqtt", "services", native: true, state: :stopped)

    install = fn slug -> send(test_pid, {:install, slug}) && :installed end
    start_orchestrator([broker], %{install_default: install}, default_apps: ["core_mqtt"])

    messages = collect_until({:gate, :engine})
    assert [{:install, "core_mqtt"}, {:gate, :tree}, {:boot_start, "core_mqtt"} | _] = messages
  end

  test "an installed default app is not installed again, and boots by its own rule" do
    test_pid = self()
    broker = app("core_mqtt", "services", native: true)
    install = fn slug -> send(test_pid, {:install, slug}) && :present end
    start_orchestrator([broker], %{install_default: install}, default_apps: ["core_mqtt"])

    messages = collect_until(:complete)
    assert {:install, "core_mqtt"} in messages
    assert {:report, :native, [{"core_mqtt", :ready}]} in messages
  end

  test "a default app that cannot be installed is logged and boot carries on" do
    log =
      capture_log(fn ->
        start_orchestrator([], %{install_default: fn _slug -> {:error, :no_builtin} end},
          default_apps: ["core_mqtt"]
        )

        assert :complete in collect_until(:complete)
      end)

    assert log =~ "default app core_mqtt not installed"
  end

  test "an absent Core is ready, with a warning" do
    core_start = &CoreUnit.start(adopt: fn -> :absent end, installed: fn -> nil end, deadline: &1)

    log =
      capture_log(fn ->
        start_orchestrator([], %{core_start: core_start})
        assert {:report, :core, [{"core", :ready}]} in collect_until(:complete)
      end)

    assert log =~ "no Core container"
  end

  test "shutdown waits out a stage unit in flight, then stops apps, Core and earlier stages" do
    test_pid = self()

    start = fn
      "svc", _running? -> held(test_pid, :svc).()
      slug, _running? -> send(test_pid, {:boot_start, slug}) && :ok
    end

    apps = [
      app("app", "application"),
      app("once", "once"),
      app("svc", "services"),
      app("idle", "application", state: :stopped),
      app("broker", "services", native: true, state: :started)
    ]

    name = start_orchestrator(apps, %{boot_start: start}, stage_timeout: 60_000)
    assert_receive {:svc, unit}, 5_000
    # "broker" is native, so the native stage starts it once, and the
    # services stage starts it again beside "svc". That second start belongs
    # to the stage in flight, but its unit is a task of its own: on a loaded
    # runner it can be scheduled after "svc" is released, and would then read
    # below as a start begun after the unit returned. Take both starts first.
    assert_receive {:boot_start, "broker"}, 5_000
    assert_receive {:boot_start, "broker"}, 5_000
    %{task: %Task{pid: boot}} = :sys.get_state(name)
    boot_ref = Process.monitor(boot)

    shutdown = Task.async(fn -> Orchestrator.shutdown(name) end)
    await_phase(name, :cancelling)
    send(unit, :release)

    assert Task.await(shutdown) == {{4, 4}, :ok}
    assert_receive {:DOWN, ^boot_ref, :process, ^boot, :normal}, 5_000
    messages = drain()

    assert [{:svc, :returned} | after_unit] =
             Enum.drop_while(messages, &(&1 != {:svc, :returned}))

    refute Enum.any?(after_unit, &match?({:boot_start, _}, &1))
    refute :core_start in messages
    refute :complete in messages

    refute Enum.any?(
             messages,
             &match?({:report, stage, _} when stage in [:core, :application], &1)
           )

    stops = Enum.filter(after_unit, &(match?({:halt, _}, &1) or &1 == :core_stop))
    assert [first, second, third, :core_stop, {:halt, "svc"}] = stops
    assert Enum.sort([first, second, third]) == [{:halt, "app"}, {:halt, "idle"}, {:halt, "once"}]
    assert %{phase: :stopping} = :sys.get_state(name)
  end

  describe "shutdown under podman" do
    defp group_apps do
      [
        app("app", "application"),
        app("once", "once"),
        app("svc", "services"),
        app("broker", "services", native: true, state: :started)
      ]
    end

    test "stops each group's containers in one call, bounded by the group budget less 2 s, before its halts" do
      test_pid = self()

      stop_containers = fn slugs, budget ->
        send(test_pid, {:stop_containers, Enum.sort(slugs), budget})
        {:ok, slugs, []}
      end

      name = start_orchestrator(group_apps(), %{stop_containers: stop_containers}, boot: false)

      assert Orchestrator.shutdown(name) == {{3, 3}, :ok}

      stops =
        Enum.filter(
          drain(),
          &(match?({tag, _} when tag == :halt, &1) or
              match?({:stop_containers, _, _}, &1) or &1 == :core_stop)
        )

      assert [
               {:stop_containers, ["app", "once"], 33_000},
               h1,
               h2,
               :core_stop,
               {:stop_containers, ["svc"], 33_000},
               {:halt, "svc"}
             ] = stops

      assert Enum.sort([h1, h2]) == [{:halt, "app"}, {:halt, "once"}]
    end

    test "slugs the group stop failed to stop are still halted, each on its own" do
      test_pid = self()

      stop_containers = fn slugs, _budget ->
        send(test_pid, :group_stop)
        {:ok, [], Enum.map(slugs, &{"addon_" <> &1, {:failed, :stop, "boom"}})}
      end

      name =
        start_orchestrator(
          [app("app", "application"), app("once", "once")],
          %{stop_containers: stop_containers},
          boot: false
        )

      assert Orchestrator.shutdown(name) == {{2, 2}, :ok}
      assert_receive :group_stop, 5_000
      assert_receive {:halt, "app"}, 5_000
      assert_receive {:halt, "once"}, 5_000
    end

    test "a group stop past its bound is cut off and the halts still run within the budget" do
      test_pid = self()

      stop_containers = fn _slugs, _budget ->
        send(test_pid, {:stopping, self()})
        Process.sleep(:infinity)
      end

      name =
        start_orchestrator([app("app", "application")], %{stop_containers: stop_containers},
          boot: false,
          app_stop_timeout: 300,
          halt_floor: 100
        )

      shutdown = Task.async(fn -> Orchestrator.shutdown(name) end)
      assert_receive {:stopping, stopper}, 5_000
      ref = Process.monitor(stopper)
      assert Task.await(shutdown, 5_000) == {{1, 1}, :ok}
      assert_receive {:DOWN, ^ref, :process, ^stopper, :killed}, 5_000
      assert_receive {:halt, "app"}, 5_000
    end
  end

  test "shutdown ends a boot waiting out a gate interval at once" do
    test_pid = self()
    engine = fn -> send(test_pid, {:gate, :engine}) && {:error, :down} end

    gates =
      Map.new([:tree, :network, :api], &{&1, gate(test_pid, &1)}) |> Map.put(:engine, engine)

    name =
      start_orchestrator([app("a", "application")], %{gates: gates},
        gate_interval: 60_000,
        gate_tries: 2
      )

    assert_receive {:gate, :engine}, 5_000
    %{task: %Task{pid: boot}} = :sys.get_state(name)
    boot_ref = Process.monitor(boot)

    shutdown = Task.async(fn -> Orchestrator.shutdown(name) end)
    assert Task.await(shutdown, 5_000) == {{1, 1}, :ok}
    assert_receive {:DOWN, ^boot_ref, :process, ^boot, :normal}, 5_000

    messages = drain()
    assert {:halt, "a"} in messages
    refute {:gate, :network} in messages
    refute {:gate, :engine} in messages
  end

  test "a boot task crash stops the orchestrator, and its restart boots again" do
    counter = :counters.new(1, [])

    list = fn ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 1, do: raise("listing failed")
      [app("a", "application")]
    end

    name = start_orchestrator([], %{list: list})
    pid = Process.whereis(name)
    ref = Process.monitor(pid)

    # The DOWN waits on two crash reports, the task's and the orchestrator's,
    # each written by the dying process itself before it exits: a log write
    # stalled on a loaded runner holds it back, however quick the stop is.
    assert_receive {:DOWN, ^ref, :process, ^pid, {:boot_crashed, {%RuntimeError{}, _stack}}},
                   5_000

    assert {:boot_start, "a"} in collect_until(:complete)
    assert %{phase: :up} = await_boot(name)
    assert Process.whereis(name) != pid
  end

  test "resume during a stop is remembered, and boots once the stop ends" do
    test_pid = self()

    name =
      start_orchestrator([app("a", "application")], %{
        halt: fn _slug -> held(test_pid, :halt).() end
      })

    collect_until(:complete)
    await_boot(name)

    shutdown = Task.async(fn -> Orchestrator.shutdown(name) end)
    assert_receive {:halt, unit}, 5_000
    Orchestrator.resume(name)
    assert %{resume: true} = :sys.get_state(name)
    send(unit, :release)

    assert {{1, 1}, :ok} = Task.await(shutdown)
    assert {:gate, :tree} in collect_until(:complete)
    assert %{phase: :up} = await_boot(name)
  end

  test "Core stops by a deadline that leaves the earlier group its bound" do
    test_pid = self()

    core_stop = fn deadline ->
      send(test_pid, {:core_deadline, deadline})
      blocking(test_pid, :core_stopping).()
    end

    apps = [app("app", "application"), app("init", "initialize")]

    name =
      start_orchestrator(apps, %{core_stop: core_stop},
        boot: false,
        app_stop_timeout: 50,
        stop_margin: 0
      )

    shutdown = Task.async(fn -> Orchestrator.shutdown(name, 300) end)
    assert {{2, 2}, {:error, :timeout}} = Task.await(shutdown, 2_000)
    assert_received {:core_deadline, deadline}
    assert deadline in 1..250
    assert_received {:halt, "init"}
  end

  test "a listing that fails still stops Core" do
    name = start_orchestrator([], %{list: fn -> exit(:no_answer) end}, boot: false)

    log = capture_log(fn -> assert Orchestrator.shutdown(name) == {{0, 0}, :ok} end)
    assert_received :core_stop
    assert log =~ "could not list apps"
  end

  test "the stop outlives a crash of the orchestrator" do
    test_pid = self()

    name =
      start_orchestrator(
        [app("a", "application")],
        %{halt: fn _slug -> held(test_pid, :halt).() end},
        boot: false
      )

    {:ok, _caller} = Task.start(fn -> Orchestrator.shutdown(name) end)
    assert_receive {:halt, unit}, 5_000
    pid = Process.whereis(name)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000

    send(unit, :release)
    assert_receive {:halt, :returned}, 5_000
    assert_receive :core_stop, 5_000
  end

  test "an orchestrator started mid-shutdown does not boot, and a resume boots it" do
    name = start_orchestrator([app("a", "application")], %{in_flight?: fn -> true end})
    assert %{phase: :stopping, task: nil} = :sys.get_state(name)
    refute_received {:gate, :tree}

    Orchestrator.resume(name)
    assert {:boot_start, "a"} in collect_until(:complete)
  end

  test "the tree gate retries on its own short interval" do
    test_pid = self()
    counter = :counters.new(1, [])

    tree = fn ->
      :counters.add(counter, 1, 1)
      if :counters.get(counter, 1) == 1, do: {:error, :starting}, else: :ok
    end

    gates = Map.new([:engine, :network, :api], &{&1, gate(test_pid, &1)}) |> Map.put(:tree, tree)
    start_orchestrator([], %{gates: gates}, gate_interval: 60_000)
    assert_receive {:gate, :engine}, 5_000
  end

  test "a partial gates override keeps the default gates it leaves out" do
    test_pid = self()
    gates = Map.new([:engine, :network, :api], &{&1, gate(test_pid, &1)})

    log =
      capture_log(fn ->
        start_orchestrator([], %{gates: gates})
        assert {:gate, :engine} in collect_until(:complete)
      end)

    assert log =~ "gate tree passed"
  end

  test "apps are imported, then a process ensured per app, through the units" do
    test_pid = self()
    ensure = fn slug -> send(test_pid, {:ensure, slug}) && :ok end
    import = fn -> send(test_pid, :imported) end

    start_orchestrator(
      [app("a", "application"), app("b", "services")],
      %{ensure: ensure, import: import},
      boot: false
    )

    assert drain() == [:imported, {:ensure, "a"}, {:ensure, "b"}]
  end

  describe "core stage" do
    test "Core start gets the stage budget as its deadline" do
      test_pid = self()
      core_start = fn deadline -> send(test_pid, {:core_deadline, deadline}) && :ok end
      start_orchestrator([], %{core_start: core_start}, stage_timeout: 4_321)
      assert {:core_deadline, 4_321} in collect_until(:complete)
    end

    test "a failed Core start is reported failed and boot carries on" do
      start_orchestrator([app("a", "application")], %{core_start: fn _ -> {:error, :no_image} end})

      messages = collect_until(:complete)
      assert {:report, :core, [{"core", :failed}]} in messages
      assert {:boot_start, "a"} in messages
    end

    test "a hung Core start is carried past at the budget and left running" do
      test_pid = self()
      core_start = fn _deadline -> blocking(test_pid, :core_starting).() end

      start_orchestrator([app("a", "application")], %{core_start: core_start}, stage_timeout: 50)

      assert_receive {:core_starting, unit}, 5_000
      messages = collect_until(:complete)
      assert {:report, :core, [{"core", :pending}]} in messages
      assert {:boot_start, "a"} in messages
      assert Process.alive?(unit)
    end
  end

  describe "complete?/0" do
    test "is false while the boot runs, true once the default plan completes" do
      test_pid = self()

      gates =
        Map.new([:network, :engine, :api], &{&1, gate(test_pid, &1)})
        |> Map.put(:tree, held(test_pid, :tree))

      name = start_orchestrator([], %{gates: gates})
      assert_receive {:tree, tree}, 5_000
      refute Orchestrator.complete?(name)

      send(tree, :release)
      assert_receive :complete, 5_000
      await_boot(name)
      assert Orchestrator.complete?(name)
    end

    test "is false after a cancelled boot" do
      test_pid = self()
      engine = fn -> send(test_pid, {:gate, :engine}) && {:error, :down} end

      gates =
        Map.new([:tree, :network, :api], &{&1, gate(test_pid, &1)}) |> Map.put(:engine, engine)

      name = start_orchestrator([], %{gates: gates}, gate_interval: 60_000, gate_tries: 2)
      assert_receive {:gate, :engine}, 5_000
      Orchestrator.shutdown(name)
      refute Orchestrator.complete?(name)
    end

    test "is false, not a raise, when the server is dead" do
      refute Orchestrator.complete?(:no_such_orchestrator)
    end
  end

  describe "agent-dev-board flavor" do
    test "skips the Core stage, logged, and the later stages still run" do
      apps = [app("svc", "services"), app("app", "application")]

      log =
        capture_log(fn ->
          name = start_orchestrator(apps, %{agent?: fn -> true end})

          assert collect_until(:complete) == [
                   {:gate, :tree},
                   {:gate, :patches},
                   {:report, :native, []},
                   {:gate, :engine},
                   {:gate, :network},
                   {:gate, :dist},
                   {:gate, :api},
                   {:report, :initialize, []},
                   {:report, :system, []},
                   {:boot_start, "svc"},
                   {:report, :services, [{"svc", :ready}]},
                   {:boot_start, "app"},
                   {:report, :application, [{"app", :ready}]},
                   :complete
                 ]

          assert %{phase: :up, task: nil} = await_boot(name)
          assert Orchestrator.complete?(name)
        end)

      assert log =~ "Boot: Core stage skipped (agent-dev-board flavor)"
      refute_received :core_start
    end

    test "a patches gate that never finishes is carried past, and the order holds" do
      test_pid = self()
      patches = fn -> send(test_pid, {:gate, :patches}) && {:error, :loading} end

      gates =
        Map.new([:tree, :engine, :network, :dist, :api], &{&1, gate(test_pid, &1)})
        |> Map.put(:patches, patches)

      name = start_orchestrator([], %{agent?: fn -> true end, gates: gates})
      messages = collect_until(:complete)

      assert Enum.count(messages, &(&1 == {:gate, :patches})) == 3

      assert [:tree, :patches, :engine, :network, :dist, :api] =
               for({:gate, g} <- messages, uniq: true, do: g)

      await_boot(name)
      assert Orchestrator.complete?(name)
    end

    test "the default flavor runs no dist or patches gate" do
      start_orchestrator([])
      messages = collect_until(:complete)
      assert {:gate, :api} in messages
      refute {:gate, :dist} in messages
      refute {:gate, :patches} in messages
    end

    defp dist_gates(test_pid, dist),
      do:
        Map.new([:tree, :patches, :engine, :network, :api], &{&1, gate(test_pid, &1)})
        |> Map.put(:dist, dist)

    test "a dist claim still starting is retried, and api waits for it" do
      test_pid = self()
      counter = :counters.new(1, [])

      dist = fn ->
        :counters.add(counter, 1, 1)
        send(test_pid, {:gate, :dist})
        if :counters.get(counter, 1) < 3, do: {:error, :starting}, else: :ok
      end

      start_orchestrator([], %{agent?: fn -> true end, gates: dist_gates(test_pid, dist)})
      messages = collect_until(:complete)

      assert [{:gate, :network}, {:gate, :dist}, {:gate, :dist}, {:gate, :dist}, {:gate, :api}] =
               Enum.filter(
                 messages,
                 &match?({:gate, name} when name in [:network, :dist, :api], &1)
               )
    end

    test "a fatal dist failure halts the boot before api, loudly" do
      test_pid = self()
      dist = fn -> send(test_pid, {:gate, :dist}) && {:fatal, :node_gone} end

      log =
        capture_log([level: :error], fn ->
          name =
            start_orchestrator([app("a", "application")], %{
              agent?: fn -> true end,
              gates: dist_gates(test_pid, dist)
            })

          assert %{phase: :up, task: nil} = await_boot(name)
          refute Orchestrator.complete?(name)
        end)

      messages = drain()
      assert Enum.count(messages, &(&1 == {:gate, :dist})) == 1
      refute {:gate, :api} in messages
      refute {:boot_start, "a"} in messages
      refute :complete in messages
      assert log =~ "Boot: gate dist failed (:node_gone); boot halted"
    end

    test "dist running out of tries halts the boot, where another gate is carried past" do
      test_pid = self()
      dist = fn -> send(test_pid, {:gate, :dist}) && {:error, :starting} end

      log =
        capture_log([level: :warning], fn ->
          name =
            start_orchestrator([app("a", "application")], %{
              agent?: fn -> true end,
              gates: dist_gates(test_pid, dist)
            })

          assert %{phase: :up, task: nil} = await_boot(name)
        end)

      messages = drain()
      assert Enum.count(messages, &(&1 == {:gate, :dist})) == 3
      refute {:gate, :api} in messages
      refute {:boot_start, "a"} in messages
      refute :complete in messages
      assert log =~ "Boot: gate dist failed ({:dist, :tries_exhausted}); boot halted"
    end

    test "dist without an address is waited out past its tries, then the boot goes on" do
      test_pid = self()
      counter = :counters.new(1, [])
      waits = 7

      dist = fn ->
        :counters.add(counter, 1, 1)
        send(test_pid, {:gate, :dist})
        if :counters.get(counter, 1) <= waits, do: {:error, :no_address}, else: :ok
      end

      log =
        capture_log([level: :warning], fn ->
          start_orchestrator([app("a", "application")], %{
            agent?: fn -> true end,
            gates: dist_gates(test_pid, dist)
          })

          messages = collect_until(:complete)
          assert Enum.count(messages, &(&1 == {:gate, :dist})) == waits + 1
          assert {:gate, :api} in messages
          assert {:boot_start, "a"} in messages
        end)

      assert log =~ "Boot: gate dist waiting for a LAN address"
      # The first wait is info; of the rest, waits 3 and 6 start a round.
      assert length(String.split(log, "waiting for a LAN address")) - 1 == 2
      refute log =~ "boot halted"
    end

    test "dist that gets its address still halts after a full set of tries while starting" do
      test_pid = self()
      counter = :counters.new(2, [])

      dist = fn ->
        send(test_pid, {:gate, :dist})

        if :counters.get(counter, 1) < 3 do
          :counters.add(counter, 1, 1)
          {:error, :no_address}
        else
          :counters.add(counter, 2, 1)
          {:error, :starting}
        end
      end

      log =
        capture_log([level: :warning], fn ->
          name =
            start_orchestrator([app("a", "application")], %{
              agent?: fn -> true end,
              gates: dist_gates(test_pid, dist)
            })

          assert %{phase: :up, task: nil} = await_boot(name)
        end)

      messages = drain()
      assert :counters.get(counter, 2) == 3
      refute {:gate, :api} in messages
      refute :complete in messages
      assert log =~ "Boot: gate dist failed ({:dist, :tries_exhausted}); boot halted"
    end

    test "dist without an address for fewer than its tries still gets all its tries once starting" do
      test_pid = self()
      counter = :counters.new(2, [])

      dist = fn ->
        send(test_pid, {:gate, :dist})

        if :counters.get(counter, 1) < 2 do
          :counters.add(counter, 1, 1)
          {:error, :no_address}
        else
          :counters.add(counter, 2, 1)
          {:error, :starting}
        end
      end

      log =
        capture_log([level: :warning], fn ->
          name =
            start_orchestrator([app("a", "application")], %{
              agent?: fn -> true end,
              gates: dist_gates(test_pid, dist)
            })

          assert %{phase: :up, task: nil} = await_boot(name)
        end)

      messages = drain()
      assert :counters.get(counter, 2) == 3
      refute {:gate, :api} in messages
      refute {:boot_start, "a"} in messages
      refute :complete in messages
      assert log =~ "Boot: gate dist failed ({:dist, :tries_exhausted}); boot halted"
    end

    test "a shutdown during the no-address wait ends the boot" do
      test_pid = self()
      dist = fn -> send(test_pid, {:gate, :dist}) && {:error, :no_address} end

      name =
        start_orchestrator([app("a", "application")], %{
          agent?: fn -> true end,
          gates: dist_gates(test_pid, dist)
        })

      for _ <- 1..4, do: assert_receive({:gate, :dist}, 5_000)
      %{task: %Task{pid: boot}} = :sys.get_state(name)
      boot_ref = Process.monitor(boot)

      shutdown = Task.async(fn -> Orchestrator.shutdown(name) end)
      assert {{_, _}, :ok} = Task.await(shutdown, 5_000)
      assert_receive {:DOWN, ^boot_ref, :process, ^boot, _reason}, 5_000

      messages = drain()
      refute {:gate, :api} in messages
      refute :complete in messages
    end

    test "a gate that is not required is carried past while it has no address" do
      test_pid = self()

      network = fn -> send(test_pid, {:gate, :network}) && {:error, :no_address} end

      gates =
        Map.new([:tree, :patches, :engine, :dist, :api], &{&1, gate(test_pid, &1)})
        |> Map.put(:network, network)

      start_orchestrator([app("a", "application")], %{gates: gates})
      messages = collect_until(:complete)

      assert Enum.count(messages, &(&1 == {:gate, :network})) == 3
      assert {:boot_start, "a"} in messages
    end

    test "the container default app is installed only once dist and api are behind" do
      test_pid = self()
      install = fn slug -> send(test_pid, {:install, slug}) && :installed end

      start_orchestrator([], %{agent?: fn -> true end, install_default: install},
        default_apps: ["agent_orchestrator"]
      )

      messages = collect_until({:start, "agent_orchestrator"})
      install_at = Enum.find_index(messages, &(&1 == {:install, "agent_orchestrator"}))

      assert install_at > Enum.find_index(messages, &(&1 == {:gate, :dist}))
      assert install_at > Enum.find_index(messages, &(&1 == {:gate, :api}))
    end
  end

  describe "a retired app" do
    defp retire(test_pid, result),
      do: fn slug -> send(test_pid, {:retire, slug}) && result end

    for agent? <- [true, false] do
      test "is uninstalled after the api gate, before any stage, and logged (agent? #{agent?})" do
        apps = [app("svc", "services")]
        agent? = unquote(agent?)

        log =
          capture_log(fn ->
            start_orchestrator(apps, %{agent?: fn -> agent? end, retire: retire(self(), :ok)},
              retired_apps: ["agent_memory", "old_tool"]
            )

            messages = collect_until(:complete)

            # A missing message would be nil, and nil sorts after every integer.
            at = fn message ->
              index = Enum.find_index(messages, &(&1 == message))
              assert is_integer(index), "never saw #{inspect(message)}"
              index
            end

            assert at.({:gate, :engine}) < at.({:gate, :api})
            assert at.({:gate, :api}) < at.({:retire, "agent_memory"})
            assert at.({:retire, "agent_memory"}) < at.({:retire, "old_tool"})
            assert at.({:retire, "old_tool"}) < at.({:boot_start, "svc"})
          end)

        assert log =~ "Boot: retired app agent_memory uninstalled"
        assert log =~ "Boot: retired app old_tool uninstalled"
      end
    end

    test "that is not installed is passed over without a word" do
      log =
        capture_log(fn ->
          start_orchestrator([], %{agent?: fn -> true end, retire: retire(self(), :absent)},
            retired_apps: ["agent_memory"]
          )

          assert {:retire, "agent_memory"} in collect_until(:complete)
        end)

      refute log =~ "retired app"
    end

    test "whose uninstall fails, raises or outlasts its budget does not hold up the boot" do
      test_pid = self()

      retire = fn
        "fails" -> send(test_pid, {:retire, "fails"}) && {:error, :busy}
        "raises" -> send(test_pid, {:retire, "raises"}) && raise("engine gone")
        "hangs" -> blocking(test_pid, {:retire, "hangs"}).()
      end

      log =
        capture_log(fn ->
          name =
            start_orchestrator(
              [app("app", "application")],
              %{agent?: fn -> true end, retire: retire},
              retired_apps: ["fails", "raises", "hangs"],
              stage_timeout: 200
            )

          messages = collect_until(:complete)
          assert {:boot_start, "app"} in messages
          await_boot(name)
          assert Orchestrator.complete?(name)
        end)

      assert log =~
               "Boot: retired app fails not uninstalled ({:error, :busy}); the next boot retries"

      assert log =~ "Boot: retired app raises not uninstalled"
      assert log =~ "Boot: retired app hangs not uninstalled ({:error, :timeout})"
    end

    test "whose uninstall is killed is logged, and the boot goes on" do
      retire = fn _slug -> Process.exit(self(), :kill) end

      log =
        capture_log(fn ->
          name =
            start_orchestrator(
              [app("app", "application")],
              %{agent?: fn -> true end, retire: retire},
              retired_apps: ["killed"]
            )

          assert {:boot_start, "app"} in collect_until(:complete)
          await_boot(name)
          assert Orchestrator.complete?(name)
        end)

      assert log =~ "Boot: retired app killed not uninstalled ({:error, {:exit, :killed}})"
    end
  end

  describe "a container default app" do
    test "is installed beside the boot, which completes without awaiting the pull" do
      test_pid = self()

      install = fn
        "agent_orchestrator" = slug -> held(test_pid, {:install, slug}, :installed).()
        _native -> :present
      end

      start_orchestrator([], %{install_default: install},
        default_apps: ["core_mqtt", "agent_orchestrator"]
      )

      assert_receive {{:install, "agent_orchestrator"}, pulling}, 5_000
      assert :complete in collect_until(:complete)
      refute_received {:start, "agent_orchestrator"}

      send(pulling, :release)
      assert_receive {:start, "agent_orchestrator"}, 5_000
    end

    test "already installed is left alone" do
      test_pid = self()
      install = fn slug -> send(test_pid, {:install, slug}) && :present end

      log =
        capture_log(fn ->
          start_orchestrator([], %{install_default: install},
            default_apps: ["agent_orchestrator"]
          )

          assert {:install, "agent_orchestrator"} in collect_until(
                   {:install, "agent_orchestrator"}
                 )

          assert :complete in collect_until(:complete)
          refute_receive {:start, "agent_orchestrator"}, 100
        end)

      refute log =~ "default app"
    end

    test "that fails to install is retried until it installs, then started" do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      install = fn _slug ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) < 2,
          do: {:error, :pull_failed},
          else: :installed
      end

      log =
        capture_log(fn ->
          start_orchestrator([], %{install_default: install},
            default_apps: ["agent_orchestrator"],
            install_retry_min: 1,
            install_retry_max: 5
          )

          assert_receive {:start, "agent_orchestrator"}, 5_000
        end)

      assert log =~ "not installed: {:error, :pull_failed}; retrying in"
      assert Agent.get(calls, & &1) == 3
    end

    test "backs off, doubling up to the cap" do
      test_pid = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      install = fn _slug ->
        n = Agent.get_and_update(calls, &{&1 + 1, &1 + 1})
        send(test_pid, {:installing, n})
        {:error, :pull_failed}
      end

      log =
        capture_log(fn ->
          start_orchestrator([], %{install_default: install},
            default_apps: ["agent_orchestrator"],
            install_retry_min: 10,
            install_retry_max: 40
          )

          assert_receive {:installing, 5}, 5_000
        end)

      delays = for [_, ms] <- Regex.scan(~r/retrying in (\d+) ms/, log), do: ms
      assert Enum.take(delays, 4) == ["10", "20", "40", "40"]
      refute log =~ "retrying in 80 ms"
    end

    test "that raises on install is retried too" do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      install = fn _slug ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0,
          do: raise("boom"),
          else: :installed
      end

      log =
        capture_log(fn ->
          start_orchestrator([], %{install_default: install},
            default_apps: ["agent_orchestrator"],
            install_retry_min: 1,
            install_retry_max: 5
          )

          assert_receive {:start, "agent_orchestrator"}, 5_000
        end)

      assert log =~ "boom"
      assert log =~ "retrying in"
    end

    test "is not retried once a shutdown begins" do
      test_pid = self()

      install = fn _slug ->
        send(test_pid, {:installing, self()})
        {:error, :pull_failed}
      end

      log =
        capture_log(fn ->
          name =
            start_orchestrator([], %{install_default: install},
              default_apps: ["agent_orchestrator"],
              install_retry_min: 60_000,
              install_retry_max: 60_000
            )

          assert_receive {:installing, unit}, 5_000
          ref = Process.monitor(unit)
          assert_receive {:DOWN, ^ref, :process, ^unit, _reason}, 5_000
          assert :complete in collect_until(:complete)
          # Orders the first failure's cast before the shutdown.
          :sys.get_state(name)
          Orchestrator.shutdown(name)

          # Injected rather than awaited: the phase, not timing, is under test.
          %{epoch: epoch} = :sys.get_state(name)
          send(name, {:retry_default, epoch, "agent_orchestrator", 2})
          GenServer.cast(name, {:default_failed, epoch, "agent_orchestrator", 2, :pull_failed})
          :sys.get_state(name)

          refute_receive {:installing, _unit}, 100
        end)

      assert length(String.split(log, "retrying in")) - 1 == 1
    end

    test "a retry left over from an earlier boot is dropped" do
      test_pid = self()
      install = fn slug -> send(test_pid, {:install, slug}) && :present end

      name =
        start_orchestrator([], %{install_default: install},
          default_apps: ["agent_orchestrator"],
          install_retry_min: 1
        )

      # The install unit runs beside the boot, so :complete does not order it.
      assert_receive {:install, "agent_orchestrator"}, 5_000
      assert :complete in collect_until(:complete)
      flush_messages()

      log =
        capture_log(fn ->
          send(name, {:retry_default, make_ref(), "agent_orchestrator", 2})
          GenServer.cast(name, {:default_failed, make_ref(), "agent_orchestrator", 1, :x})
          :sys.get_state(name)
          refute_receive {:install, _slug}, 100
        end)

      refute log =~ "retrying in"
    end

    test "after a shutdown and resume, only the new boot's chain runs" do
      test_pid = self()

      install = fn _slug ->
        send(test_pid, {:installing, self()})
        {:error, :pull_failed}
      end

      log =
        capture_log(fn ->
          name =
            start_orchestrator([], %{install_default: install},
              default_apps: ["agent_orchestrator"],
              install_retry_min: 60_000,
              install_retry_max: 60_000
            )

          assert_receive {:installing, unit}, 5_000
          ref = Process.monitor(unit)
          assert_receive {:DOWN, ^ref, :process, ^unit, _reason}, 5_000
          assert :complete in collect_until(:complete)
          %{epoch: old} = :sys.get_state(name)

          Orchestrator.shutdown(name)
          Orchestrator.resume(name)

          assert_receive {:installing, unit}, 5_000
          ref = Process.monitor(unit)
          assert_receive {:DOWN, ^ref, :process, ^unit, _reason}, 5_000
          assert %{epoch: new} = :sys.get_state(name)
          assert new != old

          send(name, {:retry_default, old, "agent_orchestrator", 2})
          GenServer.cast(name, {:default_failed, old, "agent_orchestrator", 2, :stale})
          :sys.get_state(name)

          refute_receive {:installing, _unit}, 100
        end)

      refute log =~ ":stale"
    end
  end

  test "default apps install once each in order: native before the tree gate, container after the gates" do
    test_pid = self()
    install = fn slug -> send(test_pid, {:install, slug}) && :installed end

    start_orchestrator([], %{install_default: install},
      default_apps: ["core_mqtt", "agent_orchestrator"]
    )

    messages = collect_until({:start, "agent_orchestrator"})
    installs = for {:install, slug} <- messages, do: slug
    assert installs == ["core_mqtt", "agent_orchestrator"]

    assert [{:install, "core_mqtt"}, {:gate, :tree} | _] = messages

    assert Enum.find_index(messages, &(&1 == {:install, "agent_orchestrator"})) >
             Enum.find_index(messages, &(&1 == {:gate, :api}))
  end

  test "a default app's kind is asked once, so a second answer cannot move it" do
    test_pid = self()
    install = fn slug -> send(test_pid, {:install, slug}) && :present end

    native? = fn slug ->
      send(test_pid, {:native?, slug})
      slug == "core_mqtt"
    end

    start_orchestrator([], %{install_default: install, builtin_native?: native?},
      default_apps: ["core_mqtt", "agent_orchestrator"]
    )

    messages = collect_until(:complete)
    assert Enum.count(messages, &match?({:native?, _}, &1)) == 2
  end

  test "a failed or hung app stop is counted, and does not hold the rest back" do
    test_pid = self()

    stop = fn
      "bad" -> {:error, :gone}
      "hung" -> blocking(test_pid, :hung).()
      slug -> send(test_pid, {:halt, slug}) && :ok
    end

    apps = [app("bad", "application"), app("hung", "application"), app("good", "application")]
    name = start_orchestrator(apps, %{halt: stop}, boot: false, app_stop_timeout: 50)

    assert Orchestrator.shutdown(name) == {{1, 3}, :ok}
    assert_received {:halt, "good"}
    assert_received :core_stop
  end

  # The unit, not the orchestrator, keeps it to the first boot in the VM.
  test "stale backup staging is swept before any app process starts or anything boots" do
    test_pid = self()
    sweep = fn -> send(test_pid, :sweep) && :ok end
    ensure = fn slug -> send(test_pid, {:ensure, slug}) && :ok end
    install = fn slug -> send(test_pid, {:install, slug}) && :present end
    broker = app("core_mqtt", "services", native: true)
    overrides = %{sweep: sweep, ensure: ensure, install_default: install}

    start_orchestrator([broker, app("a", "initialize")], overrides, default_apps: ["core_mqtt"])

    assert [:sweep, {:ensure, "core_mqtt"}, {:ensure, "a"}, {:install, "core_mqtt"} | rest] =
             collect_until(:complete)

    refute :sweep in rest
  end

  test "with boot off nothing is swept" do
    test_pid = self()
    start_orchestrator([], %{sweep: fn -> send(test_pid, :sweep) && :ok end}, boot: false)
    refute_received :sweep
  end

  test "resume boots again after a shutdown" do
    name = start_orchestrator([app("a", "application")])
    collect_until(:complete)
    await_boot(name)

    assert {{1, 1}, :ok} = Orchestrator.shutdown(name)
    Orchestrator.resume(name)

    assert {:boot_start, "a"} in collect_until(:complete)
    assert %{phase: :up} = await_boot(name)
  end

  test "an app reported up is ignored while booting" do
    test_pid = self()
    gates = Map.new([:engine, :network, :api], &{&1, gate(test_pid, &1)})
    gates = Map.put(gates, :tree, blocking(test_pid, :tree))

    name = start_orchestrator([], %{gates: gates}, gate_timeout: 60_000)
    assert_receive {:tree, _pid}, 5_000

    Orchestrator.up("late", name)
    assert %{phase: :booting} = :sys.get_state(name)
    refute_received {:boot_start, "late"}
  end

  test "an app reported up once boot is over is given its boot rule" do
    name = start_orchestrator([app("late", "application")])
    assert {:boot_start, "late"} in collect_until(:complete)
    assert %{phase: :up} = await_boot(name)

    Orchestrator.up("late", name)
    assert_receive {:boot_start, "late"}, 5_000
  end

  test "with boot off, an app reported up is given no boot rule" do
    name = start_orchestrator([], %{}, boot: false)
    assert %{phase: :up} = :sys.get_state(name)

    Orchestrator.up("late", name)
    _ = :sys.get_state(name)
    refute_receive {:boot_start, "late"}, 100
  end
end
