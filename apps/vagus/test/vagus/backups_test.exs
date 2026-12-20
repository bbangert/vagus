defmodule Vagus.BackupsTest do
  @moduledoc """
  M4-P6-T2: `Vagus.Backups`' on-disk store (scan/index/list/get/delete) and
  the `create_partial`/`restore_partial` orchestration on top of it (§A4).

  Each test starts its own named `Vagus.Backups` instance pointed at a tmp
  dir (never touches the app's supervised singleton) but installs real apps
  through `Vagus.AppFixtures`. `async: false` because
  `Vagus.Addon.Backend.Fake`'s call recorder is a single global table.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Vagus.AppFixtures

  alias Vagus.Addon.{Backend, Config}
  alias Vagus.Backups
  alias Vagus.TestSupport.TarBomb

  import Bitwise, only: [<<<: 2]

  @backend Backend.Fake

  setup do
    prev_backend = Application.fetch_env(:vagus, :addon_backend)
    Application.put_env(:vagus, :addon_backend, @backend)

    on_exit(fn ->
      case prev_backend do
        {:ok, backend} -> Application.put_env(:vagus, :addon_backend, backend)
        :error -> Application.delete_env(:vagus, :addon_backend)
      end
    end)

    # The data root is nested so the staging root beside it is this test's own.
    base = Path.join(System.tmp_dir!(), "vagus-bk-#{System.unique_integer([:positive])}")
    data_root = Path.join(base, "data")
    backup_dir = Path.join(data_root, "backup")
    server = :"backups_test_#{System.unique_integer([:positive])}"
    {:ok, _pid} = Backups.start_link(name: server, dir: backup_dir, data_root: data_root)
    on_exit(fn -> File.rm_rf(base) end)
    %{data_root: data_root, backup_dir: backup_dir, server: server}
  end

  defp fixture_config(slug, overrides) do
    base = %{
      "name" => "Test Addon",
      "version" => "1.0",
      "slug" => slug,
      "description" => "d",
      "arch" => ["amd64"],
      "image" => "homeassistant/{arch}-addon-test",
      "host_network" => true
    }

    {:ok, config} = Config.parse(Map.merge(base, overrides))
    config
  end

  # Installs into the real, global app store, and creates the app's data dir
  # under `data_root`.
  defp install(slug, data_root, state \\ :started, user_options \\ %{}, overrides \\ %{}) do
    config = fixture_config(slug, overrides)
    install_app(config, state: state, options: user_options)

    data_dir = Path.join([data_root, "addons", "data", slug])
    File.mkdir_p!(data_dir)
    config
  end

  defp data_dir(data_root, slug), do: Path.join([data_root, "addons", "data", slug])

  describe "scan/index (GenServer)" do
    test "a tar written directly into the dir is picked up on reload", %{
      backup_dir: dir,
      server: server
    } do
      spec = %{
        slug: "abc12345",
        name: "Direct backup",
        addons: [],
        supervisor_version: "2026.07.3"
      }

      to = Path.join(dir, "abc12345.tar")
      {:ok, ^to} = Vagus.Backup.create(spec, date: "2026-01-01T00:00:00Z", to: to)

      :ok = Backups.reload(server)

      assert [%{backup: %{"slug" => "abc12345"}}] = Backups.list(server)
      assert {:ok, %{backup: %{"name" => "Direct backup"}}} = Backups.get("abc12345", server)
    end

    test "get/2 on an unknown slug is :error", %{server: server} do
      assert :error = Backups.get("nope", server)
    end
  end

  describe "create_partial/3" do
    test "an installed hot add-on: tar written + indexed, content lists the add-on", %{
      data_root: dr,
      backup_dir: backup_dir,
      server: server
    } do
      slug = "core_hot"
      install(slug, dr)
      File.write!(Path.join(data_dir(dr, slug), "state.txt"), "hello")

      assert {:ok, backup_slug} =
               Backups.create_partial(nil, [slug],
                 server: server,
                 data_root: dr,
                 date: "2026-07-21T00:00:00Z"
               )

      assert {:ok, %{backup: b, path: path}} = Backups.get(backup_slug, server)
      assert b["name"] =~ "Partial backup"
      assert [%{"slug" => ^slug, "name" => "Test Addon", "version" => "1.0"}] = b["addons"]
      assert File.exists?(path)
      assert File.ls!(Backups.staging_root(backup_dir)) == []

      {:ok, tar} = File.read(path)

      {:ok, %{addon: addon, data: files}} =
        Vagus.TestSupport.BackupData.expand(Vagus.Backup.extract_addon(tar, slug))

      assert addon["state"] == "started"
      assert Map.new(files)["state.txt"] == "hello"
    end

    test "a not-installed slug aborts before anything is written", %{
      data_root: dr,
      server: server
    } do
      assert {:error, {:not_installed, "ghost"}} =
               Backups.create_partial(nil, ["ghost"], server: server, data_root: dr)

      assert Backups.list(server) == []
    end

    test "a hot add-on runs its hooks around the tar", %{
      data_root: dr,
      server: server
    } do
      slug = "core_hot_hooks"
      install(slug, dr, :started, %{}, %{"backup_pre" => "dump", "backup_post" => "undump"})
      id = "addon_" <> slug
      engine = Vagus.Runtime.Engine.Fake.start()
      Vagus.Runtime.Engine.Fake.put_container(engine, id)

      assert {:ok, _backup_slug} =
               Backups.create_partial(nil, [slug],
                 server: server,
                 data_root: dr,
                 engine_opts: [engine: Vagus.Runtime.Engine.Fake, fake: engine]
               )

      assert for({:exec, [^id, argv]} <- Vagus.Runtime.Engine.Fake.calls(engine), do: argv) ==
               [["/bin/sh", "-c", "dump"], ["/bin/sh", "-c", "undump"]]
    end

    test "a cold add-on is stopped and started again by its own backup", %{
      data_root: dr,
      server: server
    } do
      slug = "core_cold"
      install(slug, dr, :started, %{}, %{"backup" => "cold"})
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      :ok = @backend.reset_calls()

      assert {:ok, backup_slug} =
               Backups.create_partial(nil, [slug], server: server, data_root: dr)

      ops = Enum.map(@backend.calls_for("addon_" <> slug), &elem(&1, 0))
      assert [:stop, :remove | started] = ops
      assert :start in started
      assert {:ok, %{state: :started}} = app_info(slug)

      {:ok, %{path: path}} = Backups.get(backup_slug, server)
      {:ok, %{addon: addon}} = Vagus.Backup.extract_addon_file(path, slug)
      assert addon["state"] == "started"
    end

    # A container the engine failed to stop could write under the tar.
    test "a cold add-on whose strict stop fails is not snapshotted and is started again", %{
      data_root: dr,
      backup_dir: backup_dir,
      server: server
    } do
      slug = "core_cold_stuck"
      install(slug, dr, :started, %{}, %{"backup" => "cold"})
      stub_app_steps()

      backup =
        Task.async(fn -> Backups.create_partial(nil, [slug], server: server, data_root: dr) end)

      assert_receive {:step, :stop, %{slug: ^slug, strict: true}, task}, 5_000
      send(task, {:outcome, {:error, :econnrefused}})
      assert_receive {:step, :start, %{slug: ^slug}, task}, 5_000
      send(task, {:outcome, {:ok, %{container_id: "c2"}}})

      assert {:error, {:backup_failed, ^slug, {:stop, :econnrefused}}} = Task.await(backup)
      refute_received {:step, :snapshot, _input, _task}
      assert Backups.list(server) == []
      assert File.ls!(Backups.staging_root(backup_dir)) == []
      assert {:ok, %{state: :started}} = app_info(slug)
    end

    test "a stopped cold add-on is snapshotted and left stopped", %{
      data_root: dr,
      server: server
    } do
      slug = "core_stopped"
      install(slug, dr, :stopped, %{}, %{"backup" => "cold"})
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      :ok = @backend.reset_calls()

      assert {:ok, backup_slug} =
               Backups.create_partial(nil, [slug],
                 server: server,
                 data_root: dr,
                 backend: __MODULE__.ExitedBackend
               )

      refute Enum.any?(@backend.calls(), &match?({op, _} when op in [:create, :start], &1))
      assert {:ok, %{state: :stopped}} = app_info(slug)
      {:ok, %{path: path}} = Backups.get(backup_slug, server)
      {:ok, tar} = File.read(path)
      {:ok, %{addon: addon}} = Vagus.Backup.extract_addon(tar, slug)
      assert addon["state"] == "stopped"
    end

    test "a busy app fails the whole backup by name; the app before it is running again", %{
      data_root: dr,
      backup_dir: backup_dir,
      server: server
    } do
      cold = "core_busy_cold"
      busy = "core_busy_busy"
      install(cold, dr, :started, %{}, %{"backup" => "cold"})
      install(busy, dr, :started)
      stub_app_steps()

      stopping = Task.async(fn -> Vagus.App.stop(busy) end)
      assert_receive {:step, :stop, %{slug: ^busy}, held}, 5_000

      backup =
        Task.async(fn ->
          Backups.create_partial(nil, [cold, busy], server: server, data_root: dr)
        end)

      assert_receive {:step, :stop, %{slug: ^cold}, task}, 5_000
      send(task, {:outcome, {:ok, %{was_running: true}}})
      assert_receive {:step, :snapshot, %{slug: ^cold, staging_dir: staging}, task}, 5_000
      send(task, {:outcome, {:ok, Path.join(staging, cold <> ".tar.gz")}})
      assert_receive {:step, :start, %{slug: ^cold}, task}, 5_000
      send(task, {:outcome, {:ok, %{container_id: "c2"}}})

      assert {:error, {:busy, ^busy}} = Task.await(backup)
      assert {:ok, %{state: :started}} = app_info(cold)
      assert Backups.list(server) == []
      assert File.ls!(Backups.staging_root(backup_dir)) == []

      send(held, {:outcome, {:ok, %{was_running: true}}})
      assert :ok = Task.await(stopping)
    end

    # The op's reply to a dead caller is its last act, so it is the one
    # barrier the test can wait on from the app process itself.
    defp notify_reply_to(slug, caller) do
      [{app, _value}] = Registry.lookup(Vagus.App.Directory, {:slug, slug})
      test = self()

      :sys.install(
        app,
        {fn
           :watching, {:out, reply, {^caller, _tag}}, _name ->
             send(test, {:replied, reply})
             :done

           :watching, _event, _name ->
             :watching
         end, :watching}
      )
    end

    test "a backup caller killed mid-tar leaves the cold app started by its own op", %{
      data_root: dr,
      server: server
    } do
      slug = "core_orphaned"
      install(slug, dr, :started, %{}, %{"backup" => "cold"})
      stub_app_steps()

      {caller, ref} =
        spawn_monitor(fn ->
          Backups.create_partial(nil, [slug], server: server, data_root: dr)
        end)

      assert_receive {:step, :stop, %{slug: ^slug}, task}, 5_000
      send(task, {:outcome, {:ok, %{was_running: true}}})
      assert_receive {:step, :snapshot, %{slug: ^slug}, task}, 5_000
      notify_reply_to(slug, caller)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}

      send(task, {:outcome, {:ok, "/gone/#{slug}.tar.gz"}})
      assert_receive {:step, :start, %{slug: ^slug}, task}, 5_000
      send(task, {:outcome, {:ok, %{container_id: "c2"}}})

      assert_receive {:replied, {:ok, "/gone/core_orphaned.tar.gz"}}, 5_000
      assert {:ok, %{state: :started}} = app_info(slug)
    end

    test "the boot sweep clears staging a crashed VM left behind", %{
      data_root: dr,
      backup_dir: backup_dir,
      server: server
    } do
      leftover = Path.join(Backups.staging_root(backup_dir), "backup-deadbeef-1")
      File.mkdir_p!(leftover)
      File.write!(Path.join(leftover, "core_x.tar.gz"), "partial")

      parent = Path.join([dr, "addons", "data"])
      File.mkdir_p!(Path.join([parent, ".restore-core_a-1", "sub"]))
      File.mkdir_p!(Path.join(parent, "core_a"))

      assert :ok = Backups.sweep_stale(server: server, data_root: dr)

      refute File.exists?(Backups.staging_root(backup_dir))
      assert File.ls!(parent) == ["core_a"]
    end

    # Backup callers and app operations outlive a restart of the store.
    test "a restart of the store leaves live backup and restore staging alone", %{
      data_root: dr,
      backup_dir: backup_dir,
      server: server
    } do
      {:ok, %{staging_dir: staging}} = Backups.begin_partial("live", server: server)
      restore = Path.join([dr, "addons", "data", ".restore-core_a-1"])
      File.mkdir_p!(restore)

      :ok = GenServer.stop(server)
      {:ok, _pid} = Backups.start_link(name: server, dir: backup_dir, data_root: dr)

      assert File.dir?(staging)
      assert File.dir?(restore)
    end

    test "each backup stages in its own new root-only dir in the data root", %{
      data_root: dr,
      backup_dir: backup_dir,
      server: server
    } do
      root = Path.join(dr, ".backup-staging")
      assert Backups.staging_root(backup_dir) == root
      opts = [server: server, date: "2026-07-21T00:00:00Z"]

      assert {:ok, %{staging_dir: a, slug: slug}} = Backups.begin_partial("same", opts)
      assert {:ok, %{staging_dir: b, slug: ^slug}} = Backups.begin_partial("same", opts)
      assert a != b
      assert Path.dirname(a) == root and Path.dirname(b) == root
      assert File.dir?(a) and File.dir?(b)
      assert {:ok, %File.Stat{mode: mode}} = File.stat(root)
      assert Bitwise.band(mode, 0o777) == 0o700

      File.mkdir!(Path.join(root, "backup-#{slug}-7"))

      assert {:error, {:staging, :eexist}} =
               Backups.begin_partial("same", [unique: 7] ++ opts)
    end
  end

  describe "finish_partial/2" do
    test "lands the outer tar on disk in the backup dir and removes the staging", %{
      backup_dir: backup_dir,
      server: server
    } do
      opts = [server: server, date: "2026-07-21T00:00:00Z"]
      {:ok, %{staging_dir: staging} = handle} = Backups.begin_partial("disk", opts)
      inner = Path.join(staging, "core_disk.tar.gz")
      addon = %{slug: "core_disk", version: "1", data_dir: "/nonexistent"}
      :ok = Vagus.Backup.write_addon_tar(Map.put(addon, :system, %{"name" => "Disk"}), inner)
      inner_bytes = File.read!(inner)

      assert {:ok, slug} = Backups.finish_partial(handle, ["core_disk"])

      path = Path.join(backup_dir, "#{slug}.tar")
      assert {:ok, %{path: ^path, size_bytes: size}} = Backups.get(slug, server)
      assert File.stat!(path).size == size
      {:ok, members} = :erl_tar.extract(String.to_charlist(path), [:memory])
      assert [{~c"./backup.json", _json}, {~c"./core_disk.tar.gz", ^inner_bytes}] = members
      assert File.ls!(backup_dir) == ["#{slug}.tar"]
      refute File.exists?(staging)
    end

    test "an outer tar that fails to build leaves nothing staged or stored", %{
      backup_dir: backup_dir,
      server: server
    } do
      {:ok, %{staging_dir: staging} = handle} = Backups.begin_partial("bad", server: server)
      File.write!(Path.join(staging, "core_bad.tar.gz"), "not a tar")

      assert {:error, {:inner_tar, "core_bad", _reason}} =
               Backups.finish_partial(handle, ["core_bad"])

      refute File.exists?(staging)
      assert File.ls!(backup_dir) == []
    end
  end

  describe "restore_partial/3" do
    test "round-trip: files + user_options restored, add-on restarted (was started)", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore"
      install(slug, dr, :started, %{"greet" => "hi"})
      dd = data_dir(dr, slug)
      File.write!(Path.join(dd, "keep.txt"), "original")

      {:ok, backup_slug} =
        Backups.create_partial(nil, [slug],
          server: server,
          data_root: dr,
          date: "2026-07-21T00:00:00Z"
        )

      # Drift after the backup was taken.
      File.write!(Path.join(dd, "keep.txt"), "mutated")
      File.write!(Path.join(dd, "extra.txt"), "should be gone")
      set_app(slug, options: %{"greet" => "bye"})

      :ok = @backend.reset_calls()

      assert :ok =
               Backups.restore_partial(backup_slug, [slug],
                 server: server,
                 data_root: dr,
                 backend: @backend
               )

      assert File.read!(Path.join(dd, "keep.txt")) == "original"
      refute File.exists?(Path.join(dd, "extra.txt"))
      assert restore_leftovers(dr) == []
      assert {:ok, %{state: :started, user_options: %{"greet" => "hi"}}} = app_info(slug)

      calls = @backend.calls()
      assert Enum.any?(calls, &match?({:stop, "addon_" <> ^slug}, &1))
      assert Enum.any?(calls, &match?({:start, _}, &1))
    end

    test "empty directories come back, with their permission bits", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore_dirs"
      install(slug, dr, :stopped)
      dd = data_dir(dr, slug)
      File.mkdir_p!(Path.join(dd, "pgdata/pg_replslot"))
      File.write!(Path.join(dd, "pgdata/PG_VERSION"), "17")
      File.chmod!(Path.join(dd, "pgdata"), 0o700)
      File.chmod!(Path.join(dd, "pgdata/pg_replslot"), 0o750)

      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)
      File.rm_rf!(Path.join(dd, "pgdata"))

      assert :ok =
               Backups.restore_partial(backup_slug, [slug],
                 server: server,
                 data_root: dr,
                 backend: @backend
               )

      mode = &Bitwise.band(File.stat!(Path.join(dd, &1)).mode, 0o777)
      assert File.dir?(Path.join(dd, "pgdata/pg_replslot"))
      assert File.ls!(Path.join(dd, "pgdata/pg_replslot")) == []
      assert mode.("pgdata") == 0o700
      assert mode.("pgdata/pg_replslot") == 0o750
      assert File.read!(Path.join(dd, "pgdata/PG_VERSION")) == "17"
    end

    # Intended, not incidental: `protected` is a per-install security setting,
    # not add-on data, so a restore of the add-on's `/data` must not silently
    # re-grant (or revoke) device access the user set independently. Only
    # `POST /addons/{slug}/security` moves it; a restore sets the options alone.
    test "a restore leaves the add-on's protection mode untouched", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore_protected"
      install(slug, dr, :stopped, %{"greet" => "hi"})
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)

      # Turned off AFTER the backup was taken — the restore must not roll it
      # back to the protected default the tar knows nothing about.
      set_app(slug, protected: false)

      assert :ok =
               Backups.restore_partial(backup_slug, [slug],
                 server: server,
                 data_root: dr,
                 backend: @backend
               )

      assert {:ok, %{protected: false, user_options: %{"greet" => "hi"}}} = app_info(slug)
    end

    test "a stopped-at-backup-time add-on is not restarted on restore", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore_stopped"
      install(slug, dr, :stopped)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)

      :ok = @backend.reset_calls()

      assert :ok =
               Backups.restore_partial(backup_slug, [slug],
                 server: server,
                 data_root: dr,
                 backend: @backend
               )

      refute Enum.any?(@backend.calls(), &match?({:start, _}, &1))
      assert {:ok, %{state: :stopped}} = app_info(slug)
    end

    test "backed-up options the installed schema rejects are dropped; the data still restores",
         %{data_root: dr, server: server} do
      slug = "core_restore_schema"
      install(slug, dr, :stopped, %{"greet" => "hi"}, %{"schema" => %{"greet" => "str"}})
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "backed up")
      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)

      install(slug, dr, :stopped, %{"greet" => 42}, %{"schema" => %{"greet" => "int"}})
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "since")

      log =
        capture_log(fn ->
          assert :ok = Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
        end)

      assert log =~ "keeping the current options"
      assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "backed up"
      assert {:ok, %{user_options: %{"greet" => 42}}} = app_info(slug)
    end

    # Backed up while running, so the restore starts it again.
    defp backed_up_app(slug, dr, server) do
      install(slug, dr, :started, %{"greet" => "hi"})
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "backed up")
      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "since")
      set_app(slug, options: %{"greet" => "since"})
      stub_app_steps()
      backup_slug
    end

    defp restore_leftovers(dr),
      do:
        dr |> Path.join("addons/data") |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "."))

    test "a running app is stopped, swapped and started by its own op, in that order", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore_running"
      backup_slug = backed_up_app(slug, dr, server)

      restore =
        Task.async(fn ->
          Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
        end)

      assert_receive {:step, :stop, %{slug: ^slug}, task}, 5_000
      send(task, {:outcome, {:ok, %{was_running: true}}})
      assert_receive {:step, :swap_data, %{staging_dir: staging}, task}, 5_000
      assert Path.dirname(staging) == Path.dirname(data_dir(dr, slug))
      assert File.read!(Path.join(staging, "f.txt")) == "backed up"
      send(task, {:outcome, {:ok, data_dir(dr, slug)}})
      assert_receive {:step, :set_options, %{options: %{"greet" => "hi"} = raw}, task}, 5_000
      send(task, {:outcome, {:ok, raw}})
      assert_receive {:step, :start, %{user_options: %{"greet" => "hi"}}, task}, 5_000
      send(task, {:outcome, {:ok, %{container_id: "c2"}}})

      assert :ok = Task.await(restore)
      assert restore_leftovers(dr) == []
      assert {:ok, %{state: :started, user_options: %{"greet" => "hi"}}} = app_info(slug)
    end

    test "a busy app aborts the restore by name, its data untouched", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore_busy"
      backup_slug = backed_up_app(slug, dr, server)
      stopping = Task.async(fn -> Vagus.App.stop(slug) end)
      assert_receive {:step, :stop, %{slug: ^slug}, held}, 5_000

      assert {:error, {:restore, ^slug, :busy}} =
               Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)

      assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "since"
      assert restore_leftovers(dr) == []

      send(held, {:outcome, {:ok, %{was_running: true}}})
      assert :ok = Task.await(stopping)
    end

    test "a failed swap fails the restore before the options or a start", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore_swap"
      backup_slug = backed_up_app(slug, dr, server)

      restore =
        Task.async(fn ->
          Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
        end)

      assert_receive {:step, :stop, %{slug: ^slug}, task}, 5_000
      send(task, {:outcome, {:ok, %{was_running: true}}})
      assert_receive {:step, :swap_data, _input, task}, 5_000
      send(task, {:outcome, {:error, :exdev}})

      assert {:error, {:restore, ^slug, :exdev}} = Task.await(restore)
      refute_received {:step, :start, _input, _task}
      assert restore_leftovers(dr) == []
      assert {:ok, %{user_options: %{"greet" => "since"}}} = app_info(slug)
    end

    # The stop the engine failed may have left the container writing the dir.
    test "a strict stop's engine error fails the restore before the swap; the app runs on", %{
      data_root: dr,
      server: server
    } do
      slug = "core_restore_stop"
      backup_slug = backed_up_app(slug, dr, server)

      restore =
        Task.async(fn ->
          Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
        end)

      assert_receive {:step, :stop, %{slug: ^slug, strict: true}, task}, 5_000
      send(task, {:outcome, {:error, :econnrefused}})
      assert_receive {:step, :start, %{slug: ^slug}, task}, 5_000
      send(task, {:outcome, {:ok, %{container_id: "c2"}}})

      assert {:error, {:restore, ^slug, {:stop, :econnrefused}}} = Task.await(restore)
      refute_received {:step, :swap_data, _input, _task}
      assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "since"
      assert restore_leftovers(dr) == []
      assert {:ok, %{state: :started, user_options: %{"greet" => "since"}}} = app_info(slug)
    end

    test "restore onto a not-installed slug errors", %{data_root: dr, server: server} do
      slug = "core_src"
      install(slug, dr)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)
      forget_app(slug)

      assert {:error, message} =
               Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)

      assert message =~ "is not installed"
    end

    test "restore of a slug absent from the backup errors", %{data_root: dr, server: server} do
      slug = "core_present"
      ghost = "core_ghost"
      install(slug, dr)
      install(ghost, dr)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)

      assert {:error, message} =
               Backups.restore_partial(backup_slug, [ghost], server: server, data_root: dr)

      assert message =~ "not in backup"
    end

    test "restoring an unknown backup slug errors", %{data_root: dr, server: server} do
      assert {:error, _reason} =
               Backups.restore_partial("nosuchbk", ["whatever"], server: server, data_root: dr)
    end

    test "pre-flight (W2): a later slug failing means an earlier slug is never touched", %{
      data_root: dr,
      server: server
    } do
      slug = "core_preflight_ok"
      ghost = "core_preflight_missing"
      install(slug, dr)
      install(ghost, dr)
      File.write!(Path.join(data_dir(dr, slug), "keep.txt"), "original")

      {:ok, backup_slug} =
        Backups.create_partial(nil, [slug], server: server, data_root: dr)

      :ok = @backend.reset_calls()

      assert {:error, message} =
               Backups.restore_partial(backup_slug, [slug, ghost],
                 server: server,
                 data_root: dr,
                 backend: @backend
               )

      assert message =~ "not in backup"
      # `slug` (which IS valid/installed/in-backup) must not have been
      # stopped/wiped just because `ghost` (checked second) fails pre-flight.
      assert @backend.calls() == []
      assert File.read!(Path.join(data_dir(dr, slug), "keep.txt")) == "original"
    end

    for {label, free, message} <- [
          {"bytes", %{bytes: 64 * 1024 * 1024, inodes: 1_000_000},
           "Not enough free space to restore: needs 65 MiB, 64 MiB available"},
          {"inodes", %{bytes: 1 <<< 40, inodes: 1_025},
           "Not enough free space to restore: needs 1027 files, 1025 available"}
        ] do
      test "data that does not fit the free #{label} fails in pre-flight", %{
        data_root: dr,
        server: server
      } do
        slug = "core_full"
        install(slug, dr)
        File.write!(Path.join(data_dir(dr, slug), "f.txt"), "since")
        members = [{~c"./addon.json", "{}"}, {~c"./data/a", "1"}, {~c"./data/b", ""}]
        backup_slug = backup_with_inner(slug, members, server)
        :ok = @backend.reset_calls()
        test = self()

        free_space = fn path ->
          send(test, {:measured, path})
          {:ok, unquote(Macro.escape(free))}
        end

        assert {:error, unquote(message)} =
                 Backups.restore_partial(backup_slug, [slug],
                   server: server,
                   data_root: dr,
                   backend: @backend,
                   free_space: free_space
                 )

        assert_received {:measured, measured}
        assert measured == Path.join([dr, "addons", "data"])
        assert @backend.calls() == []
        assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "since"
        assert restore_leftovers(dr) == []
      end
    end

    test "free space that cannot be read fails the restore; unlimited inodes do not", %{
      data_root: dr,
      server: server
    } do
      slug = "core_df"
      install(slug, dr, :stopped)
      backup_slug = backup_with_inner(slug, [{~c"./addon.json", "{}"}], server)

      restore =
        &Backups.restore_partial(backup_slug, [slug],
          server: server,
          data_root: dr,
          free_space: &1
        )

      assert {:error, "Could not read the free space to restore into; see the log"} =
               restore.(fn _path -> {:error, :timeout} end)

      assert :ok = restore.(fn _path -> {:ok, %{bytes: 1 <<< 40, inodes: :unlimited}} end)
    end
  end

  # As an uploaded backup may carry it: `addon_json` verbatim beside staged data.
  defp backup_with_addon_json(slug, addon_json, server),
    do:
      backup_with_inner(
        slug,
        [{~c"./addon.json", addon_json}, {~c"./data/f.txt", "from the backup"}],
        server
      )

  defp backup_with_inner(slug, members, server) do
    inner = Path.join(System.tmp_dir!(), "vagus-inner-#{System.unique_integer([:positive])}")
    :ok = :erl_tar.create(String.to_charlist(inner), members, [:compressed])
    gz = File.read!(inner)
    File.rm!(inner)
    backup_with_gz(slug, gz, server)
  end

  defp backup_with_gz(slug, gz, server) do
    backup_slug = "m#{System.unique_integer([:positive])}" |> String.slice(0, 8)
    backup_json = Jason.encode!(%{"slug" => backup_slug, "name" => "upload", "type" => "partial"})
    outer = Path.join(System.tmp_dir!(), "vagus-outer-#{System.unique_integer([:positive])}")

    :ok =
      :erl_tar.create(String.to_charlist(outer), [
        {~c"./backup.json", backup_json},
        {String.to_charlist("./#{slug}.tar.gz"), gz}
      ])

    {:ok, ^backup_slug} = Backups.put_path(outer, server)
    File.rm!(outer)
    backup_slug
  end

  describe "restore_partial/3 of a malformed backup" do
    for {label, addon_json} <- [
          {"not an object", "1"},
          {"not JSON", "{"},
          {"a non-object user", ~s({"user":"bad"})},
          {"non-object options", ~s({"user":{"options":[1]}})},
          {"a non-string state", ~s({"state":1})}
        ] do
      test "#{label} fails in pre-flight, nothing staged or touched", %{
        data_root: dr,
        server: server
      } do
        slug = "core_malformed"
        install(slug, dr)
        File.write!(Path.join(data_dir(dr, slug), "f.txt"), "since")
        backup_slug = backup_with_addon_json(slug, unquote(addon_json), server)
        :ok = @backend.reset_calls()

        assert {:error, "Addon core_malformed's backup is malformed"} =
                 Backups.restore_partial(backup_slug, [slug],
                   server: server,
                   data_root: dr,
                   backend: @backend
                 )

        assert @backend.calls() == []
        assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "since"
        assert restore_leftovers(dr) == []
      end
    end

    for {label, members, message} <- [
          {"an inner tar without addon.json", [{~c"./data/f.txt", "from the backup"}],
           "Addon core_malformed's backup is malformed"},
          {"a data member escaping the app dir",
           [{~c"./addon.json", "{}"}, {~c"./data/../../escape.txt", "out"}],
           "Addon core_malformed's backup has a path outside its data directory: " <>
             "data/../../escape.txt"}
        ] do
      test "#{label} fails in pre-flight, nothing staged or touched", %{
        data_root: dr,
        server: server
      } do
        slug = "core_malformed"
        install(slug, dr)
        File.write!(Path.join(data_dir(dr, slug), "f.txt"), "since")
        backup_slug = backup_with_inner(slug, unquote(Macro.escape(members)), server)
        :ok = @backend.reset_calls()

        assert {:error, unquote(message)} =
                 Backups.restore_partial(backup_slug, [slug],
                   server: server,
                   data_root: dr,
                   backend: @backend
                 )

        assert @backend.calls() == []
        assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "since"
        assert restore_leftovers(dr) == []
      end
    end

    test "a tar feature restore cannot honour is named, not called malformed", %{
      data_root: dr,
      server: server
    } do
      slug = "core_sparse"
      install(slug, dr)
      tar = TarBomb.member("./addon.json", "0", "{}") <> TarBomb.member("./data/s", "S", "")
      backup_slug = backup_with_gz(slug, :zlib.gzip(tar <> TarBomb.trailer()), server)

      assert {:error,
              "Addon core_sparse's backup uses a tar feature restore does not support (sparse)"} =
               Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
    end

    test "a forged long-name header is refused as malformed, before it is read", %{
      data_root: dr,
      server: server
    } do
      slug = "core_heavy"
      install(slug, dr)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "since")
      bomb = :zlib.gzip(Vagus.TestSupport.TarBomb.longname(20_000_000))
      backup_slug = backup_with_gz(slug, bomb, server)
      :ok = @backend.reset_calls()

      assert {:error, "Addon core_heavy's backup is malformed"} =
               Backups.restore_partial(backup_slug, [slug],
                 server: server,
                 data_root: dr,
                 backend: @backend
               )

      assert @backend.calls() == []
      assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "since"
    end

    test "absent user, options and state are accepted", %{
      data_root: dr,
      server: server
    } do
      slug = "core_bare"
      install(slug, dr, :stopped, %{"greet" => "kept"})
      backup_slug = backup_with_addon_json(slug, "{}", server)

      assert :ok = Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
      assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "from the backup"
      assert restore_leftovers(dr) == []
    end
  end

  # The pre-flight estimate against what staging really writes: it may only
  # overestimate.
  # The index holds every backup's `backup.json` for as long as it runs.
  test "an index entry's strings are its own, not slices of what was read", %{
    backup_dir: bd,
    data_root: dr
  } do
    long = String.duplicate("n", 100)
    backup_json = Jason.encode!(%{"slug" => "refs0001", "name" => long, "type" => "partial"})

    :ok =
      :erl_tar.create(String.to_charlist(Path.join(bd, "refs.tar")), [
        {~c"./backup.json", backup_json}
      ])

    scanned = :"backups_scan_#{System.unique_integer([:positive])}"
    {:ok, _pid} = Backups.start_link(name: scanned, dir: bd, data_root: dr)

    {:ok, %{backup: %{"name" => name}}} = Backups.get("refs0001", scanned)
    assert name == long
    assert :binary.referenced_byte_size(name) == byte_size(long)
  end

  describe "restore_partial/3 space estimate" do
    defmodule CountingApp do
      @moduledoc false
      def restore(_slug, staging_dir, _options, _start?, opts) do
        entries = Path.wildcard(Path.join(staging_dir, "**"), match_dot: true)
        send(opts[:test_pid], {:staged, entries})
        :ok
      end
    end

    # A file-only archive: staging makes every parent, none of them listed.
    test "counts the parents a file-only archive never lists", %{data_root: dr, server: server} do
      slug = "core_deep"
      install(slug, dr, :stopped)
      deep = fn i -> "d#{i}/" <> Enum.join(List.duplicate("d", 19), "/") end

      tar =
        Enum.reduce(1..64, TarBomb.member("./addon.json", "0", "{}"), fn i, acc ->
          acc <> TarBomb.member("./data/#{deep.(i)}/f", "0", "")
        end) <> TarBomb.trailer()

      gz = :zlib.gzip(tar)
      assert needs(slug, gz).inodes == 1 + 64 * 21
      backup_slug = backup_with_gz(slug, gz, server)
      free = %{bytes: 1 <<< 40, inodes: 1024 + 1 + 64 * 21 - 1}

      assert {:error, "Not enough free space to restore: needs 2369 files, 2368 available"} =
               Backups.restore_partial(backup_slug, [slug],
                 server: server,
                 data_root: dr,
                 free_space: fn _path -> {:ok, free} end
               )
    end

    test "never counts fewer files than staging writes, in any member order", %{
      data_root: dr,
      server: server
    } do
      slug = "core_tree"
      install(slug, dr, :stopped)
      :rand.seed(:exsss, {194, 2, 3})

      for _round <- 1..40 do
        members = random_tree()

        tar =
          Enum.join([TarBomb.member("./addon.json", "0", "{}") | members]) <> TarBomb.trailer()

        gz = :zlib.gzip(tar)
        %{inodes: inodes, bytes: bytes} = needs(slug, gz)
        backup_slug = backup_with_gz(slug, gz, server)

        assert :ok =
                 Backups.restore_partial(backup_slug, [slug],
                   server: server,
                   data_root: dr,
                   app: CountingApp,
                   test_pid: self()
                 )

        assert_received {:staged, staged}
        assert inodes >= length(staged), "#{inodes} < #{length(staged)} for #{inspect(members)}"
        assert bytes >= length(staged) * 4096
      end
    end

    # Directories a few deep over three names a level, so paths share
    # prefixes; listed directories arrive before, between or after their
    # files, and some never.
    defp random_tree do
      dirs =
        for _ <- 1..:rand.uniform(12) do
          for _ <- 1..:rand.uniform(5), do: "d#{:rand.uniform(3)}"
        end

      files = for {dir, i} <- Enum.with_index(dirs), do: {:file, dir ++ ["f#{i}"]}

      listed =
        for dir <- dirs,
            :rand.uniform(2) == 1,
            do: {:dir, Enum.take(dir, :rand.uniform(length(dir)))}

      Enum.shuffle(files ++ listed)
      |> Enum.map(fn
        {:file, path} -> TarBomb.member("./data/" <> Enum.join(path, "/"), "0", "x")
        {:dir, path} -> TarBomb.header("./data/" <> Enum.join(path, "/") <> "/", 0, "5", 0o755)
      end)
    end

    defp needs(slug, gz) do
      outer = Path.join(System.tmp_dir!(), "vagus-needs-#{System.unique_integer([:positive])}")

      :ok =
        :erl_tar.create(String.to_charlist(outer), [{String.to_charlist("./#{slug}.tar.gz"), gz}])

      {:ok, %{needs: needs}} = Vagus.Backup.extract_addon_file(outer, slug)
      File.rm!(outer)
      needs
    end
  end

  # Staging reads each app's tar again; it must be the one pre-flight checked.
  describe "restore_partial/3 when the backup changes after pre-flight" do
    # An app's `addon.json` holds its options, passwords among them; the log
    # of a changed backup must not.
    for {label, change, addon_json} <- [
          {"rewritten with other data", :rewrite, "{}"},
          {"rewritten with a malformed addon.json", :rewrite,
           ~s({"user":{"options":{"password":"hunter2-secret"}})},
          {"deleted", :delete, "{}"}
        ] do
      test "#{label}: the app stops with nothing staged or touched", %{
        data_root: dr,
        server: server
      } do
        slug = "core_swapped"
        install(slug, dr)
        File.write!(Path.join(data_dir(dr, slug), "f.txt"), "since")
        backup_slug = backup_with_addon_json(slug, "{}", server)
        {:ok, %{path: path}} = Backups.get(backup_slug, server)

        other =
          backup_with_inner(
            slug,
            [{~c"./addon.json", unquote(addon_json)}, {~c"./data/g", "x"}],
            server
          )

        {:ok, %{path: other_path}} = Backups.get(other, server)
        :ok = @backend.reset_calls()

        change = fn ^slug ->
          case unquote(change) do
            :rewrite -> File.cp!(other_path, path)
            :delete -> File.rm!(path)
          end
        end

        log =
          capture_log(fn ->
            assert {:error, {:restore, ^slug, :backup_changed}} =
                     Backups.restore_partial(backup_slug, [slug],
                       server: server,
                       data_root: dr,
                       backend: @backend,
                       before_reread: change
                     )
          end)

        assert log =~ "changed after it was checked"
        refute log =~ "hunter2"
        assert @backend.calls() == []
        assert File.read!(Path.join(data_dir(dr, slug), "f.txt")) == "since"
        assert restore_leftovers(dr) == []
      end
    end
  end

  describe "restore_partial/3 when the restore raises" do
    defmodule RaisingApp do
      @moduledoc false
      def restore(_slug, staging_dir, _options, _start?, _opts) do
        true = File.regular?(Path.join(staging_dir, "f.txt"))
        raise "restore crashed"
      end
    end

    test "the staged data is removed and the raise reaches the caller", %{
      data_root: dr,
      server: server
    } do
      slug = "core_raising"
      install(slug, dr, :stopped)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")
      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)

      assert_raise RuntimeError, "restore crashed", fn ->
        Backups.restore_partial(backup_slug, [slug],
          server: server,
          data_root: dr,
          app: RaisingApp
        )
      end

      assert restore_leftovers(dr) == []
    end
  end

  # The upstream restore contract, asserted on the tar directly — the schema
  # IS the contract (plan P4-T7). A restoring HAOS coerces
  # `supervisor_version` through AwesomeVersion and compares it
  # (`backups/manager.py`), and validates each `addon.json` against
  # `SCHEMA_APP_BACKUP`, whose `system` is the full add-on config schema
  # plus a REQUIRED `repository` (`apps/validate.py`). These tests pin the
  # exact fields those checks read.
  describe "upstream restore contract (audit C2/C3/C5)" do
    # Upstream backs up whatever names an app wrote; Python stores one that
    # is not UTF-8 as its bytes, and a restore writes it back as those bytes.
    test "a file name that is not UTF-8 restores as its bytes", %{data_root: dr, server: server} do
      slug = "core_latin1"
      install(slug, dr, :stopped)
      name = <<"caf", 0xE9>>

      tar =
        TarBomb.member("./addon.json", "0", "{}") <>
          TarBomb.member("./data/" <> name, "0", "latin-1") <> TarBomb.trailer()

      backup_slug = backup_with_gz(slug, :zlib.gzip(tar), server)

      assert :ok = Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
      assert File.read!(Path.join(data_dir(dr, slug), name)) == "latin-1"
    end

    # The data dir's mode is the restore's, never the archive's, whatever
    # spelling of the root a member uses.
    for root <- ["./data/./", "./data//./", "./data/./.", "./data///", "./data/.//"] do
      test "a #{root} member does not set the data dir's mode", %{data_root: dr, server: server} do
        slug = "core_rootmode"
        install(slug, dr, :stopped)

        tar =
          TarBomb.member("./addon.json", "0", "{}") <>
            TarBomb.header(unquote(root), 0, "5", 0o777) <>
            TarBomb.header("./data/sub/", 0, "5", 0o750) <> TarBomb.trailer()

        backup_slug = backup_with_gz(slug, :zlib.gzip(tar), server)

        assert :ok = Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
        mode = &Bitwise.band(File.stat!(&1).mode, 0o777)
        assert mode.(data_dir(dr, slug)) == 0o700
        assert mode.(Path.join(data_dir(dr, slug), "sub")) == 0o750
      end
    end

    # However a writer spells them, both are read: a restore must never
    # replace an app's data without a file its backup held.
    test "members stored as ././addon.json and ././data/f restore", %{
      data_root: dr,
      server: server
    } do
      slug = "core_dotdot"
      install(slug, dr, :stopped)

      # Without `addon.json` the restore is refused as malformed.
      tar =
        TarBomb.member("././addon.json", "0", "{}") <>
          TarBomb.member("././data/f", "0", "kept") <> TarBomb.trailer()

      backup_slug = backup_with_gz(slug, :zlib.gzip(tar), server)

      assert :ok = Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
      assert File.read!(Path.join(data_dir(dr, slug), "f")) == "kept"
    end

    # Upstream writes app tars with Python's `tarfile`, pax by default.
    test "an app tar written by Python's tarfile restores", %{data_root: dr, server: server} do
      slug = "core_python"
      install(slug, dr, :stopped)
      tar = File.read!(Path.expand("../fixtures/tar/python_pax.tar", __DIR__))
      backup_slug = backup_with_gz(slug, :zlib.gzip(tar), server)

      assert :ok = Backups.restore_partial(backup_slug, [slug], server: server, data_root: dr)
      dd = data_dir(dr, slug)
      assert File.read!(Path.join(dd, "ünïcödé-日本語.txt")) == "ü"
      assert File.read!(Path.join(dd, String.duplicate("l", 120) <> ".txt")) == "long one"
      assert File.read!(Path.join(dd, "empty")) == ""

      assert Bitwise.band(File.stat!(Path.join(dd, String.duplicate("p", 90))).mode, 0o777) ==
               0o750

      refute File.exists?(Path.join(dd, "link"))
    end

    test "backup.json: version-shaped supervisor_version, extra round-trip, MB sizes", %{
      data_root: dr,
      server: server
    } do
      slug = "core_contract"
      install(slug, dr)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "hello")

      extra = %{"supervisor.backup_request_date" => "2026-07-30T00:00:00Z"}

      {:ok, backup_slug} =
        Backups.create_partial(nil, [slug], server: server, data_root: dr, extra: extra)

      {:ok, %{backup: b, path: path}} = Backups.get(backup_slug, server)

      # A real version string, not "vagus" (C2) — and the SAME version the
      # API claims, so the tar and the wire tell one story.
      assert b["supervisor_version"] == Vagus.API.StaticData.supervisor_version()
      assert b["supervisor_version"] =~ ~r/^\d{4}\.\d{2}(\.\d+)?$/

      # Core keys automatic-backup identity off extra (C5).
      assert b["extra"] == extra

      # Per-addon size is an MB float (C5) — strictly smaller than the byte
      # count could ever be for a non-empty inner tar.
      assert [%{"size" => size}] = b["addons"]
      assert is_float(size) and size > 0 and size < 1

      # And the tar's own copy agrees with the index.
      {:ok, %{backup: from_disk}} = Vagus.Backup.read_file(path)
      assert from_disk["supervisor_version"] == b["supervisor_version"]
      assert from_disk["extra"] == extra
    end

    test "addon.json's system block satisfies SCHEMA_APP_SYSTEM's requirements", %{
      data_root: dr,
      server: server
    } do
      slug = "core_system"
      install(slug, dr)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)
      {:ok, %{path: path}} = Backups.get(backup_slug, server)
      {:ok, %{addon: addon}} = Vagus.Backup.extract_addon_file(path, slug)

      system = addon["system"]

      # The base add-on config schema's required keys…
      assert system["name"] == "Test Addon"
      assert system["version"] == "1.0"
      assert system["slug"] == slug
      assert system["description"] == "d"
      # …the shape-stable optionals a restore needs (availability + image)…
      assert system["arch"] == ["amd64"]
      assert system["image"] == "homeassistant/{arch}-addon-test"
      # …and SCHEMA_APP_SYSTEM's own required addition. Not in any store
      # repository here, so the detached fallback.
      assert system["repository"] == "core"

      # SCHEMA_APP_BACKUP's siblings.
      assert addon["user"]["version"] == "1.0"
      assert addon["state"] in ["started", "stopped"]
    end

    test "an old tar claiming supervisor_version \"vagus\" still indexes and lists", %{
      backup_dir: dir,
      server: server
    } do
      # Written by a pre-phase-4 Vagus — tolerated on read; it simply stays
      # HAOS-unrestorable (scratchpad decision, 2026-07-30).
      spec = %{slug: "0ldvagus", name: "Old tar", addons: [], supervisor_version: "vagus"}
      to = Path.join(dir, "0ldvagus.tar")
      {:ok, ^to} = Vagus.Backup.create(spec, date: "2026-01-01T00:00:00Z", to: to)

      :ok = Backups.reload(server)

      assert {:ok, %{backup: %{"supervisor_version" => "vagus"}}} =
               Backups.get("0ldvagus", server)
    end
  end

  describe "delete/2" do
    test "removes the tar file + index entry", %{data_root: dr, server: server} do
      slug = "core_del"
      install(slug, dr)
      File.write!(Path.join(data_dir(dr, slug), "f.txt"), "x")

      {:ok, backup_slug} = Backups.create_partial(nil, [slug], server: server, data_root: dr)
      {:ok, %{path: path}} = Backups.get(backup_slug, server)
      assert File.exists?(path)

      assert :ok = Backups.delete(backup_slug, server)
      refute File.exists?(path)
      assert :error = Backups.get(backup_slug, server)
      assert :error = Backups.delete(backup_slug, server)
    end
  end

  defmodule ExitedBackend do
    @moduledoc false
    # The fake backend, with no container running, as an engine reports a stopped app.
    alias Vagus.Addon.Backend.Fake

    defdelegate pull(spec), to: Fake
    defdelegate create(spec), to: Fake
    defdelegate start(id), to: Fake
    defdelegate stop(id, opts), to: Fake
    defdelegate remove(id, opts), to: Fake
    def state(_id), do: {:ok, :stopped}
  end
end
