defmodule Vagus.API.BackupRouterTest do
  @moduledoc """
  M4-P6-T2: the `/backups...` HTTP surface (§A4) — list/info/create/restore/
  download/upload/delete/reload, wired to `Vagus.Backups` + `Vagus.App`.

  Unlike most router tests, `Vagus.Backups` is a real supervised singleton
  whose backup directory is resolved once at `Vagus.Application` boot — so
  this file repoints it at a tmp dir via `Vagus.Backups.set_dir/2` (the same
  seam `Vagus.Addon.Store`'s tests use `{:put_catalog, ...}` for) instead of
  starting a private instance, since the router always talks to the
  singleton by its default name. `async: false`: it mutates that singleton
  plus the `:addon_backend`/`:addon_data_root` app env, and (per
  `test/vagus/api/router_test.exs`'s own comment) the async phase's
  empty-backups assertions complete before this file's sync-phase tests run.
  """
  use ExUnit.Case, async: false
  use Plug.Test

  import Vagus.AppFixtures

  alias Vagus.Addon.Backend.Fake
  alias Vagus.Addon.Config
  alias Vagus.Backups
  alias Vagus.TestSupport.TarBomb

  @opts Vagus.API.Router.init([])

  setup do
    prev_backend = Application.get_env(:vagus, :addon_backend)
    Application.put_env(:vagus, :addon_backend, Vagus.Addon.Backend.Fake)

    # Nested, so the staging root beside the data root is this test's own.
    base = Path.join(System.tmp_dir!(), "vagus-backup-rt-#{System.unique_integer([:positive])}")
    data_root = Path.join(base, "data")

    prev_root = Application.get_env(:vagus, :addon_data_root)
    Application.put_env(:vagus, :addon_data_root, data_root)

    prev_dir = Backups.dir()
    :ok = Backups.set_dir(Path.join(data_root, "backup"))

    on_exit(fn ->
      if prev_backend,
        do: Application.put_env(:vagus, :addon_backend, prev_backend),
        else: Application.delete_env(:vagus, :addon_backend)

      if prev_root,
        do: Application.put_env(:vagus, :addon_data_root, prev_root),
        else: Application.delete_env(:vagus, :addon_data_root)

      Backups.set_dir(prev_dir)
      File.rm_rf(base)
    end)

    %{data_root: data_root}
  end

  defp fixture_config(slug, overrides \\ %{}) do
    {:ok, config} =
      %{
        "name" => "Test Addon",
        "version" => "1.0",
        "slug" => slug,
        "description" => "d",
        "arch" => ["amd64"],
        "image" => "homeassistant/{arch}-addon-test",
        "host_network" => true
      }
      |> Map.merge(overrides)
      |> Config.parse()

    config
  end

  defp install(slug, data_root, state \\ :started, overrides \\ %{}) do
    config = fixture_config(slug, overrides)
    install_app(config, state: state)

    data_dir = Path.join([data_root, "addons", "data", slug])
    File.mkdir_p!(data_dir)
    File.write!(Path.join(data_dir, "f.txt"), "hello")
    config
  end

  defp supervisor_call(method, path, body \\ nil) do
    conn = conn(method, path, body && Jason.encode!(body))
    conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn

    conn
    |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
    |> Vagus.API.Router.call(@opts)
  end

  defp addon_call(method, path, slug, grants \\ %{}, body \\ nil) do
    token = register_app_token(fixture_config(slug), identity: grants)

    conn = conn(method, path, body && Jason.encode!(body))
    conn = if body, do: put_req_header(conn, "content-type", "application/json"), else: conn

    conn
    |> put_req_header("x-supervisor-token", token)
    |> Vagus.API.Router.call(@opts)
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)

  # A hand-built outer tar (bypassing `Vagus.Backup.create/2`, which only
  # writes Vagus's own shape) — how HAOS-authored metadata gets into tests.
  defp raw_tar(members) do
    path = Path.join(System.tmp_dir!(), "vagus-rawtar-#{System.unique_integer([:positive])}.tar")

    :ok =
      :erl_tar.create(
        String.to_charlist(path),
        Enum.map(members, fn {name, content} -> {String.to_charlist(name), content} end)
      )

    bin = File.read!(path)
    File.rm!(path)
    bin
  end

  # Bounded poll for background-task completion (the `boot_starter_test.exs`
  # predicate idiom).
  defp eventually(fun, attempts \\ 200) do
    Enum.reduce_while(1..attempts, false, fn _, _ ->
      if fun.() do
        {:halt, true}
      else
        Process.sleep(25)
        {:cont, false}
      end
    end)
  end

  # Builds a REAL `multipart/form-data` raw body (W4) — exercises the
  # route-local `Plug.Parsers` call `handle_backup_upload/1` makes (B1),
  # unlike a `Plug.Test.conn/3` map body (which bypasses `Plug.Parsers`
  # entirely and would pass even if the real multipart pipeline broke).
  # `parts`: `{:file, name, filename, content_type, content}` or
  # `{:field, name, value}`.
  defp multipart_conn(path, parts) do
    boundary = "vagusTestBoundary#{System.unique_integer([:positive])}"

    conn(:post, path, build_multipart(boundary, parts))
    |> put_req_header("content-type", "multipart/form-data; boundary=#{boundary}")
  end

  defp build_multipart(boundary, parts) do
    parts_body =
      Enum.map_join(parts, "", fn
        {:file, name, filename, content_type, content} ->
          "--#{boundary}\r\n" <>
            ~s(content-disposition: form-data; name="#{name}"; filename="#{filename}"\r\n) <>
            "content-type: #{content_type}\r\n\r\n" <>
            content <> "\r\n"

        {:field, name, value} ->
          "--#{boundary}\r\n" <>
            "content-disposition: form-data; name=\"#{name}\"\r\n\r\n" <>
            value <> "\r\n"
      end)

    parts_body <> "--#{boundary}--\r\n"
  end

  defp create_backup(slug, more \\ []) do
    conn = supervisor_call(:post, "/backups/new/partial", %{"addons" => [slug | List.wrap(more)]})
    assert conn.status == 200
    body(conn)["data"]["slug"]
  end

  defp protect(slugs), do: put_env_for_test(:protected_apps, slugs)

  defp put_env_for_test(key, value) do
    prev = Application.get_env(:vagus, key)
    Application.put_env(:vagus, key, value)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:vagus, key, prev),
        else: Application.delete_env(:vagus, key)
    end)
  end

  describe "POST /backups/new/partial" do
    test "happy path: creates a backup listing the add-on, returns slug + job_id", %{
      data_root: dr
    } do
      install("core_partial", dr)

      conn = supervisor_call(:post, "/backups/new/partial", %{"addons" => ["core_partial"]})
      assert conn.status == 200
      data = body(conn)["data"]
      assert is_binary(data["slug"])
      assert is_binary(data["job_id"])
      assert String.length(data["job_id"]) == 32

      # The job_id is REAL now (audit B1/C1): it resolves, it is done, and
      # its reference carries the backup slug — the thing Core polls for.
      job_conn = supervisor_call(:get, "/jobs/#{data["job_id"]}")
      assert job_conn.status == 200
      job = body(job_conn)["data"]
      assert job["name"] == "backup_manager_partial_backup"
      assert job["reference"] == data["slug"]
      assert job["done"] == true
      assert job["errors"] == []

      assert {:ok, %{backup: b}} = Backups.get(data["slug"])
      assert Enum.any?(b["addons"], &(&1["slug"] == "core_partial"))
    end

    test "background: true returns {job_id} and the backup lands via the job", %{data_root: dr} do
      install("core_partial_bg", dr)

      conn =
        supervisor_call(:post, "/backups/new/partial", %{
          "addons" => ["core_partial_bg"],
          "background" => true
        })

      assert conn.status == 200
      job_id = body(conn)["data"]["job_id"]
      # No slug on the background response — it isn't known yet; Core reads
      # it off the finished job's reference.
      refute Map.has_key?(body(conn)["data"], "slug")

      assert eventually(fn ->
               body(supervisor_call(:get, "/jobs/#{job_id}"))["data"]["done"] == true
             end)

      job = body(supervisor_call(:get, "/jobs/#{job_id}"))["data"]
      assert job["errors"] == []
      assert {:ok, %{backup: b}} = Backups.get(job["reference"])
      assert Enum.any?(b["addons"], &(&1["slug"] == "core_partial_bg"))
    end

    test "the orchestrator anywhere in the list refuses the whole request untouched", %{
      data_root: dr
    } do
      install("core_restore_a", dr)
      install("core_restore_orch", dr)
      slug = create_backup("core_restore_a", "core_restore_orch")

      data_dir = Path.join([dr, "addons", "data", "core_restore_a"])
      File.write!(Path.join(data_dir, "f.txt"), "mutated")

      protect(["core_restore_orch"])
      put_env_for_test(:orchestrator_app, "core_restore_orch")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_restore_a", "core_restore_orch"]
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "orchestrator app cannot be restored"
      assert File.read!(Path.join(data_dir, "f.txt")) == "mutated"
    end

    test "the panel is backed up but refused a restore, the whole request untouched", %{
      data_root: dr
    } do
      install("core_restore_a", dr)
      install_app(admin_panel_config(), state: :started)
      slug = create_backup("core_restore_a", "vagus")
      assert {:ok, %{backup: b}} = Backups.get(slug)
      assert Enum.any?(b["addons"], &(&1["slug"] == "vagus"))

      data_dir = Path.join([dr, "addons", "data", "core_restore_a"])
      File.write!(Path.join(data_dir, "f.txt"), "mutated")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_restore_a", "vagus"]
        })

      assert conn.status == 400

      assert body(conn)["message"] ==
               "App Vagus admin panel is part of the device and cannot be restored"

      assert File.read!(Path.join(data_dir, "f.txt")) == "mutated"
      assert {:ok, %{state: :started, wanted: :started}} = app_info("vagus")
    end

    test "a protected app other than the orchestrator is restored", %{data_root: dr} do
      install("core_restore_p", dr)
      slug = create_backup("core_restore_p")
      data_dir = Path.join([dr, "addons", "data", "core_restore_p"])
      File.write!(Path.join(data_dir, "f.txt"), "mutated")

      protect(["agent_orchestrator", "core_restore_p"])
      put_env_for_test(:orchestrator_app, "agent_orchestrator")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_restore_p"]
        })

      assert conn.status == 200, conn.resp_body
      job = body(supervisor_call(:get, "/jobs/#{body(conn)["data"]["job_id"]}"))["data"]
      assert job["done"] == true
      assert job["errors"] == []
      assert File.read!(Path.join(data_dir, "f.txt")) == "hello"
      assert {:ok, %{state: :started}} = app_info("core_restore_p")
    end

    test "an archive of the retired agent_memory app is kept, and its restore is refused cleanly",
         %{data_root: dr} do
      install("agent_memory", dr)
      slug = create_backup("agent_memory")
      :ok = Vagus.App.Units.retire("agent_memory")

      assert {:ok, %{backup: b}} = Backups.get(slug)
      assert Enum.any?(b["addons"], &(&1["slug"] == "agent_memory"))

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{"addons" => ["agent_memory"]})

      assert conn.status == 400
      assert body(conn)["message"] == "Addon agent_memory is not installed"
      refute "agent_memory" in Vagus.App.slugs()
      refute File.exists?(Path.join([dr, "addons", "data", "agent_memory"]))
    end

    test "a non-empty password -> 400" do
      conn =
        supervisor_call(:post, "/backups/new/partial", %{"addons" => [], "password" => "secret"})

      assert conn.status == 400
      assert body(conn)["message"] =~ "protected backups are not supported"
    end

    test "homeassistant: true -> 400" do
      conn =
        supervisor_call(:post, "/backups/new/partial", %{
          "addons" => [],
          "homeassistant" => true
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "Core backup not supported"
    end

    test "a non-empty folders list -> 400" do
      conn =
        supervisor_call(:post, "/backups/new/partial", %{"addons" => [], "folders" => ["share"]})

      assert conn.status == 400
      assert body(conn)["message"] =~ "folder backup not supported"
    end

    test "a not-installed addon slug -> 400, nothing created" do
      conn = supervisor_call(:post, "/backups/new/partial", %{"addons" => ["ghost"]})
      assert conn.status == 400
      assert body(conn)["message"] =~ "ghost"
      assert Backups.list() == []
    end

    test "a cold app is stopped and started again by its own op; a hot one is left running", %{
      data_root: dr
    } do
      install("core_rt_cold", dr, :started, %{"backup" => "cold"})
      install("core_rt_hot", dr)
      Fake.reset_calls()

      conn =
        supervisor_call(:post, "/backups/new/partial", %{
          "addons" => ["core_rt_cold", "core_rt_hot"]
        })

      assert conn.status == 200, conn.resp_body
      cold = Enum.map(Fake.calls_for("addon_core_rt_cold"), &elem(&1, 0))
      assert [:stop, :remove | started] = cold
      assert :start in started
      assert {:ok, %{state: :started}} = app_info("core_rt_cold")

      assert Fake.calls_for("addon_core_rt_hot") == []
    end

    test "a protected cold app is still stopped and started by its own backup", %{data_root: dr} do
      install("core_rt_pcold", dr, :started, %{"backup" => "cold"})
      protect(["core_rt_pcold"])
      Fake.reset_calls()

      conn = supervisor_call(:post, "/backups/new/partial", %{"addons" => ["core_rt_pcold"]})

      assert conn.status == 200, conn.resp_body

      assert [:stop, :remove | started] =
               Enum.map(Fake.calls_for("addon_core_rt_pcold"), &elem(&1, 0))

      assert :start in started
      assert {:ok, %{state: :started}} = app_info("core_rt_pcold")
    end

    test "a busy app fails the backup with upstream's busy text naming it", %{data_root: dr} do
      install("core_rt_busy", dr)
      stub_app_steps()
      stopping = Task.async(fn -> Vagus.App.stop("core_rt_busy") end)
      assert_receive {:step, :stop, _input, held}, 5_000

      conn = supervisor_call(:post, "/backups/new/partial", %{"addons" => ["core_rt_busy"]})

      assert conn.status == 400
      assert body(conn)["message"] == "Another job is running for job group app_core_rt_busy"
      assert Backups.list() == []

      send(held, {:outcome, {:ok, %{was_running: true}}})
      assert :ok = Task.await(stopping)
    end

    test "addons: \"ALL\" resolves to every installed slug", %{data_root: dr} do
      install("core_all_a", dr)
      install("core_all_b", dr)

      conn = supervisor_call(:post, "/backups/new/partial", %{"addons" => "ALL"})
      assert conn.status == 200
      slug = body(conn)["data"]["slug"]

      {:ok, %{backup: b}} = Backups.get(slug)
      names = Enum.map(b["addons"], & &1["slug"])
      assert "core_all_a" in names
      assert "core_all_b" in names
    end

    test "is supervisor-only (403 for an add-on caller)", %{data_root: dr} do
      install("core_forbidden", dr)

      conn =
        conn(:post, "/backups/new/partial", Jason.encode!(%{"addons" => ["core_forbidden"]}))
        |> put_req_header("content-type", "application/json")

      token = register_app_token(fixture_config("core_forbidden"))

      conn = conn |> put_req_header("x-supervisor-token", token) |> Vagus.API.Router.call(@opts)
      assert conn.status == 403
    end
  end

  describe "GET /backups and /backups/info" do
    test "list shape: the pinned V1 entry keys", %{data_root: dr} do
      install("core_list", dr)
      slug = create_backup("core_list")

      conn = supervisor_call(:get, "/backups")
      assert conn.status == 200
      [entry] = body(conn)["data"]["backups"]

      assert entry["slug"] == slug
      assert entry["type"] == "partial"
      assert entry["protected"] == false
      assert entry["compressed"] == true
      assert entry["location"] == nil
      assert entry["locations"] == [nil]
      assert is_number(entry["size"])
      assert is_integer(entry["size_bytes"])

      assert entry["location_attributes"] == %{
               ".local" => %{"protected" => false, "size_bytes" => entry["size_bytes"]}
             }

      assert entry["content"] == %{
               "homeassistant" => false,
               "addons" => ["core_list"],
               "folders" => []
             }
    end

    test "info: same shape + days_until_stale", %{data_root: dr} do
      install("core_info", dr)
      _slug = create_backup("core_info")

      conn = supervisor_call(:get, "/backups/info")
      assert conn.status == 200
      data = body(conn)["data"]
      assert data["days_until_stale"] == 30
      assert [_entry] = data["backups"]
    end

    test "is supervisor-only (403)" do
      conn = addon_call(:get, "/backups", "whoever")
      assert conn.status == 403
    end
  end

  describe "GET /backups/{slug}/info" do
    test "detail shape", %{data_root: dr} do
      install("core_detail", dr)
      slug = create_backup("core_detail")

      conn = supervisor_call(:get, "/backups/#{slug}/info")
      assert conn.status == 200
      data = body(conn)["data"]

      assert data["slug"] == slug
      assert data["type"] == "partial"
      assert data["homeassistant"] == nil
      assert data["repositories"] == []
      assert data["folders"] == []
      assert data["extra"] == %{}
      assert [addon] = data["addons"]
      assert addon["slug"] == "core_detail"
      assert addon["version"] == "1.0"
    end

    test "unknown slug -> 404" do
      conn = supervisor_call(:get, "/backups/nosuch/info")
      assert conn.status == 404
      assert body(conn)["message"] =~ "does not exist"
    end
  end

  describe "GET /backups/{slug}/download" do
    test "raw tar bytes + attachment headers", %{data_root: dr} do
      install("core_dl", dr)
      slug = create_backup("core_dl")
      {:ok, %{path: path}} = Backups.get(slug)
      expected = File.read!(path)

      conn = supervisor_call(:get, "/backups/#{slug}/download")
      assert conn.status == 200
      assert conn.resp_body == expected
      assert get_resp_header(conn, "content-type") == ["application/tar"]

      [disposition] = get_resp_header(conn, "content-disposition")
      assert disposition =~ "attachment; filename="
      assert disposition =~ ".tar"
    end

    test "unknown slug -> 404" do
      conn = supervisor_call(:get, "/backups/nosuch/download")
      assert conn.status == 404
    end
  end

  describe "POST /backups/new/upload (real multipart, W4/B1)" do
    test "a real multipart upload with a valid tar -> {slug}" do
      spec = %{slug: "up1", name: "Uploaded", addons: [], supervisor_version: "2026.07.3"}
      to = Path.join(System.tmp_dir!(), "vagus-up1-#{System.unique_integer([:positive])}.tar")
      {:ok, ^to} = Vagus.Backup.create(spec, date: "2026-07-21T00:00:00Z", to: to)
      tar = File.read!(to)
      File.rm!(to)

      conn =
        multipart_conn("/backups/new/upload", [
          {:file, "file", "backup.tar", "application/tar", tar}
        ])
        |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
        |> Vagus.API.Router.call(@opts)

      assert conn.status == 200
      assert body(conn)["data"]["slug"] == "up1"
      assert {:ok, _entry} = Backups.get("up1")
    end

    # plug 1.21 caps uploaded files (`:file_length`) and in-memory parts
    # (`:length`) separately; these two pin which cap applies to which part.
    test "a valid backup larger than the 1MB in-memory cap is accepted" do
      spec = %{slug: "up2", name: "Uploaded big", addons: [], supervisor_version: "2026.07.3"}
      to = Path.join(System.tmp_dir!(), "vagus-up2-#{System.unique_integer([:positive])}.tar")
      {:ok, ^to} = Vagus.Backup.create(spec, date: "2026-07-21T00:00:00Z", to: to)
      {:ok, members} = :erl_tar.extract(String.to_charlist(to), [:memory])
      File.rm!(to)

      padding = {~c"padding.bin", :crypto.strong_rand_bytes(2 * 1024 * 1024)}
      tar = raw_tar(Enum.map([padding | members], fn {n, c} -> {List.to_string(n), c} end))
      assert byte_size(tar) > 1_000_000

      conn =
        multipart_conn("/backups/new/upload", [
          {:file, "file", "backup.tar", "application/tar", tar}
        ])
        |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
        |> Vagus.API.Router.call(@opts)

      assert conn.status == 200
      assert body(conn)["data"]["slug"] == "up2"
    end

    test "non-file fields over the 1MB in-memory cap -> 413" do
      conn =
        multipart_conn("/backups/new/upload", [
          {:field, "note", String.duplicate("a", 1_100_000)}
        ])
        |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")

      {Plug.Adapters.Test.Conn, %{ref: ref}} = conn.adapter

      # Raised from inside the route, so Plug.Router wraps it on the reraise.
      assert %Plug.Conn.WrapperError{reason: %Plug.Parsers.RequestTooLargeError{}} =
               catch_error(Vagus.API.Router.call(conn, @opts))

      assert_received {^ref, {413, _headers, resp_body}}
      assert Jason.decode!(resp_body)["message"] == "request body too large"
    end

    test "garbage bytes inside a real multipart body -> 400" do
      garbage = :crypto.strong_rand_bytes(256)

      conn =
        multipart_conn("/backups/new/upload", [
          {:file, "file", "junk.tar", "application/tar", garbage}
        ])
        |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
        |> Vagus.API.Router.call(@opts)

      assert conn.status == 400
    end

    test "a real multipart body with no file part -> 400" do
      conn =
        multipart_conn("/backups/new/upload", [{:field, "note", "no file attached"}])
        |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
        |> Vagus.API.Router.call(@opts)

      assert conn.status == 400
    end

    test "a non-multipart content-type POST to this route -> 400, not 415/500" do
      conn =
        conn(:post, "/backups/new/upload", "just some bytes")
        |> put_req_header("content-type", "text/plain")
        |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
        |> Vagus.API.Router.call(@opts)

      assert conn.status == 400
    end

    test "an add-on (non-supervisor) caller's multipart POST gets 403 without the body being parsed" do
      slug = "core_upload_forbidden"
      token = register_app_token(fixture_config(slug))

      conn =
        multipart_conn("/backups/new/upload", [{:field, "note", "irrelevant"}])
        |> put_req_header("x-supervisor-token", token)
        |> Vagus.API.Router.call(@opts)

      assert conn.status == 403
    end

    test "a multipart POST to a non-upload route is passed through unread, not 415/500" do
      conn =
        multipart_conn("/supervisor/reload", [{:field, "note", "irrelevant"}])
        |> put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
        |> Vagus.API.Router.call(@opts)

      assert conn.status == 200
    end
  end

  describe "POST /backups/{slug}/restore/partial" do
    test "happy path: restores files + options, returns job_id", %{data_root: dr} do
      install("core_restore", dr)
      slug = create_backup("core_restore")

      data_dir = Path.join([dr, "addons", "data", "core_restore"])
      File.write!(Path.join(data_dir, "f.txt"), "mutated")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{"addons" => ["core_restore"]})

      assert conn.status == 200

      # Real restore job (audit B1/C1): resolves and reads done.
      job_id = body(conn)["data"]["job_id"]
      job = body(supervisor_call(:get, "/jobs/#{job_id}"))["data"]
      assert job["name"] == "backup_manager_partial_restore"
      assert job["reference"] == slug
      assert job["done"] == true
      assert job["errors"] == []

      assert File.read!(Path.join(data_dir, "f.txt")) == "hello"
    end

    test "a non-empty password -> 400", %{data_root: dr} do
      install("core_restore_pw", dr)
      slug = create_backup("core_restore_pw")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_restore_pw"],
          "password" => "x"
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "protected backups are not supported"
    end

    test "homeassistant: true -> 400", %{data_root: dr} do
      install("core_restore_ha", dr)
      slug = create_backup("core_restore_ha")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_restore_ha"],
          "homeassistant" => true
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "Core restore not supported"
    end

    test "unknown backup slug -> 404" do
      conn = supervisor_call(:post, "/backups/nosuch/restore/partial", %{"addons" => []})
      assert conn.status == 404
    end

    test "an addon not in the backup -> 400", %{data_root: dr} do
      install("core_restore_present", dr)
      install("core_restore_ghost", dr)
      slug = create_backup("core_restore_present")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_restore_ghost"]
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "not in backup"
    end

    for {label, members, message} <- [
          {"a malformed addon.json",
           [{~c"./addon.json", ~s({"user":"bad"})}, {~c"./data/f.txt", "from the backup"}],
           "Addon core_restore_malformed's backup is malformed"},
          {"an inner tar without addon.json", [{~c"./data/f.txt", "from the backup"}],
           "Addon core_restore_malformed's backup is malformed"},
          {"an unsafe data member", [{~c"./addon.json", "{}"}, {~c"./data/../../x", "out"}],
           "Addon core_restore_malformed's backup has a path outside its data directory: " <>
             "data/../../x"},
          # Member names and types are the archive's bytes; the message must
          # still be a string JSON can carry.
          {"an unsafe data member whose name is not UTF-8",
           {:raw, [{"./addon.json", "0"}, {<<"./data/../caf", 0xE9>>, "0"}]},
           "Addon core_restore_malformed's backup has a path outside its data directory: " <>
             ~S("data/../caf\xE9")},
          {"a member type that is not UTF-8",
           {:raw, [{"./addon.json", "0"}, {"./data/x", <<0xFF>>}]},
           "Addon core_restore_malformed's backup holds a tar member type restore " <>
             ~S[does not support ("\xFF")]}
        ] do
      test "#{label} -> 400 naming the app, its data untouched", %{data_root: dr} do
        install("core_restore_malformed", dr)

        gz =
          case unquote(Macro.escape(members)) do
            {:raw, members} ->
              members
              |> Enum.map_join(fn {name, type} -> TarBomb.member(name, type, "{}") end)
              |> Kernel.<>(TarBomb.trailer())
              |> :zlib.gzip()

            members ->
              inner =
                Path.join(System.tmp_dir!(), "vagus-inner-#{System.unique_integer([:positive])}")

              :ok = :erl_tar.create(String.to_charlist(inner), members, [:compressed])
              gz = File.read!(inner)
              File.rm!(inner)
              gz
          end

        File.write!(
          Path.join(Backups.dir(), "malform1.tar"),
          raw_tar([
            {"./backup.json", Jason.encode!(%{"slug" => "malform1", "name" => "upload"})},
            {"./core_restore_malformed.tar.gz", gz}
          ])
        )

        :ok = Backups.reload()

        conn =
          supervisor_call(:post, "/backups/malform1/restore/partial", %{
            "addons" => ["core_restore_malformed"]
          })

        assert conn.status == 400

        assert body(conn)["message"] == unquote(message)

        data_dir = Path.join([dr, "addons", "data", "core_restore_malformed"])
        assert File.read!(Path.join(data_dir, "f.txt")) == "hello"
      end
    end

    test "a busy app fails the restore with upstream's busy text naming it", %{data_root: dr} do
      install("core_restore_busy", dr)
      slug = create_backup("core_restore_busy")
      stub_app_steps()
      stopping = Task.async(fn -> Vagus.App.stop("core_restore_busy") end)
      assert_receive {:step, :stop, _input, held}, 5_000

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_restore_busy"]
        })

      assert conn.status == 400

      assert body(conn)["message"] ==
               "Another job is running for job group app_core_restore_busy"

      send(held, {:outcome, {:ok, %{was_running: true}}})
      assert :ok = Task.await(stopping)
    end

    test "a failed restore names the app and the cause", %{data_root: dr} do
      install("core_restore_fail", dr)
      slug = create_backup("core_restore_fail")
      stub_app_steps()

      restore =
        Task.async(fn ->
          supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
            "addons" => ["core_restore_fail"]
          })
        end)

      assert_receive {:step, :stop, _input, task}, 5_000
      send(task, {:outcome, {:ok, %{was_running: true}}})
      assert_receive {:step, :swap_data, _input, task}, 5_000
      send(task, {:outcome, {:error, :exdev}})

      conn = Task.await(restore)
      assert conn.status == 400
      assert body(conn)["message"] == "Restore of addon core_restore_fail failed: :exdev"
    end
  end

  # The save path validates posted options against the add-on's schema; until
  # now the restore path did not, so a tar's `user.options` went to
  # `State.put_options/2` verbatim. That asymmetry was survivable while
  # `/backups` was supervisor-only. Since audit A4 a `hassio_role: backup`
  # add-on can upload an attacker-authored tar and restore it onto a PEER, at
  # which point "whatever the tar says" is caller-controlled input to another
  # add-on's configuration.
  describe "restore: options are validated against the installed schema" do
    defp install_with_schema(slug, data_root, schema, options) do
      {:ok, config} =
        Config.parse(%{
          "name" => "Schema Addon",
          "version" => "1.0",
          "slug" => slug,
          "description" => "d",
          "arch" => ["amd64"],
          "image" => "homeassistant/{arch}-addon-test",
          "schema" => schema
        })

      install_app(config, options: options)

      data_dir = Path.join([data_root, "addons", "data", slug])
      File.mkdir_p!(data_dir)
      File.write!(Path.join(data_dir, "f.txt"), "hello")
      config
    end

    test "options that still validate are restored", %{data_root: dr} do
      install_with_schema("core_sch_ok", dr, %{"greeting" => "str"}, %{"greeting" => "hi"})
      slug = create_backup("core_sch_ok")

      set_app("core_sch_ok", options: %{"greeting" => "changed"})

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{"addons" => ["core_sch_ok"]})

      assert conn.status == 200
      assert {:ok, %{user_options: %{"greeting" => "hi"}}} = app_info("core_sch_ok")
    end

    test "options that no longer validate are dropped, and the file restore still completes",
         %{data_root: dr} do
      install_with_schema("core_sch_bad", dr, %{"greeting" => "str"}, %{"greeting" => "hi"})
      slug = create_backup("core_sch_bad")

      # The add-on's schema tightened since the backup — same code path an
      # attacker-authored tar takes, without needing to forge one.
      {:ok, tightened} =
        Config.parse(%{
          "name" => "Schema Addon",
          "version" => "2.0",
          "slug" => "core_sch_bad",
          "description" => "d",
          "arch" => ["amd64"],
          "image" => "homeassistant/{arch}-addon-test",
          "schema" => %{"greeting" => "int"}
        })

      install_app(tightened, options: %{"greeting" => 42})

      data_dir = Path.join([dr, "addons", "data", "core_sch_bad"])
      File.write!(Path.join(data_dir, "f.txt"), "mutated")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{"addons" => ["core_sch_bad"]})

      # The restore is not failed: a schema that tightened since the backup
      # must not cost the user the data they restored.
      assert conn.status == 200
      assert File.read!(Path.join(data_dir, "f.txt")) == "hello"
      assert {:ok, %{user_options: %{"greeting" => 42}}} = app_info("core_sch_bad")
    end
  end

  describe "metadata fidelity (audit C4/C5)" do
    test "an uploaded HAOS-shaped full backup lists as what it IS, not as a Vagus partial" do
      backup_json =
        Jason.encode!(%{
          "slug" => "haosfu11",
          "type" => "full",
          "name" => "HAOS full",
          "date" => "2026-07-29T00:00:00+00:00",
          "version" => 2,
          "supervisor_version" => "2026.07.4",
          "compressed" => true,
          "protected" => true,
          "homeassistant" => "2026.7.4",
          "folders" => ["ssl", "share"],
          "addons" => [],
          "repositories" => ["https://github.com/hassio-addons/repository"],
          "extra" => %{"supervisor.backup_request_date" => "2026-07-29T00:00:00+00:00"}
        })

      File.write!(
        Path.join(Backups.dir(), "haosfu11.tar"),
        raw_tar([{"./backup.json", backup_json}])
      )

      :ok = Backups.reload()

      # The list entry: this used to claim an unprotected partial with no
      # Core content — and Core reads `protected` from location_attributes,
      # so the frontend offered a passwordless restore of an encrypted tar.
      list = body(supervisor_call(:get, "/backups"))["data"]["backups"]
      assert [entry] = Enum.filter(list, &(&1["slug"] == "haosfu11"))
      assert entry["type"] == "full"
      assert entry["protected"] == true
      assert entry["compressed"] == true
      assert entry["location_attributes"][".local"]["protected"] == true
      assert entry["content"]["homeassistant"] == true
      assert entry["content"]["folders"] == ["ssl", "share"]

      info = body(supervisor_call(:get, "/backups/haosfu11/info"))["data"]
      assert info["type"] == "full"
      assert info["protected"] == true
      assert info["homeassistant"] == "2026.7.4"
      assert info["folders"] == ["ssl", "share"]
      assert info["repositories"] == ["https://github.com/hassio-addons/repository"]
      assert info["extra"] == %{"supervisor.backup_request_date" => "2026-07-29T00:00:00+00:00"}
      assert info["supervisor_version"] == "2026.07.4"
    end

    test "extra round-trips create → info; the created tar claims the emulated version", %{
      data_root: dr
    } do
      install("core_extra_rt", dr)

      extra = %{"with_automatic_settings" => true}

      conn =
        supervisor_call(:post, "/backups/new/partial", %{
          "addons" => ["core_extra_rt"],
          "extra" => extra
        })

      assert conn.status == 200
      slug = body(conn)["data"]["slug"]

      info = body(supervisor_call(:get, "/backups/#{slug}/info"))["data"]
      assert info["extra"] == extra
      assert info["supervisor_version"] == Vagus.API.StaticData.supervisor_version()
      # Per-addon size is an MB float now, not bytes (C5).
      assert [%{"size" => size}] = info["addons"]
      assert is_float(size) and size < 1
    end

    test "unknown body keys are a 400 on create and restore (PREVENT_EXTRA)", %{data_root: dr} do
      install("core_unknownk", dr)

      conn =
        supervisor_call(:post, "/backups/new/partial", %{
          "addons" => ["core_unknownk"],
          "bogus" => 1
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "unknown keys: bogus"

      slug = create_backup("core_unknownk")

      conn =
        supervisor_call(:post, "/backups/#{slug}/restore/partial", %{
          "addons" => ["core_unknownk"],
          "nonsense" => true
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "unknown keys: nonsense"

      # The keys upstream declares but Vagus ignores stay accepted.
      conn =
        supervisor_call(:post, "/backups/new/partial", %{
          "addons" => ["core_unknownk"],
          "compressed" => false,
          "location" => nil,
          "homeassistant_exclude_database" => true
        })

      assert conn.status == 200
    end

    # One uploaded tar used to 500 `GET /backups` for EVERY caller, Core
    # included — and permanently, since the boot rescan re-indexes the file
    # and the crash hid the slug needed to DELETE it.
    test "a hostile addons list cannot 500 the listing" do
      for {label, addons} <- [
            {"strings", ["poison"]},
            {"numbers", [42]},
            {"not a list", "poison"},
            {"mixed", [%{"slug" => "real"}, "poison"]},
            # A map with no slug, or a non-string one, must not put `nil`
            # into `content.addons` — that list is slug STRINGS (Copilot).
            {"map without slug", [%{"name" => "no slug here"}]},
            {"non-string slug", [%{"slug" => 42}]}
          ] do
        slug = "hostile#{:erlang.phash2(label, 1000)}"

        backup_json =
          Jason.encode!(%{
            "slug" => slug,
            "type" => "partial",
            "name" => label,
            "date" => "2026-07-30T00:00:00+00:00",
            "version" => 2,
            "supervisor_version" => "2026.07.3",
            "addons" => addons
          })

        File.write!(
          Path.join(Backups.dir(), "#{slug}.tar"),
          raw_tar([{"./backup.json", backup_json}])
        )

        :ok = Backups.reload()

        conn = supervisor_call(:get, "/backups")
        assert conn.status == 200, "GET /backups 500'd on #{label}"

        entry = Enum.find(body(conn)["data"]["backups"], &(&1["slug"] == slug))
        assert is_list(entry["content"]["addons"])

        assert Enum.all?(entry["content"]["addons"], &is_binary/1),
               "content.addons carried a non-string on #{label}: " <>
                 inspect(entry["content"]["addons"])

        info = supervisor_call(:get, "/backups/#{slug}/info")
        assert info.status == 200, "GET info 500'd on #{label}"
        assert is_list(body(info)["data"]["addons"])

        assert Enum.all?(body(info)["data"]["addons"], &is_binary(&1["slug"])),
               "info addons carried a slugless entry on #{label}"
      end
    end

    # A `backup.json` from an older Vagus (or a hand-rolled one) omits these
    # keys entirely — the defaults must fire, not nil out the wire.
    test "a backup.json missing type/protected/compressed falls back to Vagus's own shape" do
      backup_json =
        Jason.encode!(%{
          "slug" => "minim4l",
          "name" => "Minimal",
          "date" => "2026-07-30T00:00:00+00:00",
          "version" => 2,
          "supervisor_version" => "2026.07.3",
          "addons" => []
        })

      File.write!(
        Path.join(Backups.dir(), "minim4l.tar"),
        raw_tar([{"./backup.json", backup_json}])
      )

      :ok = Backups.reload()

      entry =
        Enum.find(
          body(supervisor_call(:get, "/backups"))["data"]["backups"],
          &(&1["slug"] == "minim4l")
        )

      assert entry["type"] == "partial"
      assert entry["protected"] == false
      assert entry["compressed"] == true
      assert entry["content"]["homeassistant"] == false
      assert entry["content"]["folders"] == []

      info = body(supervisor_call(:get, "/backups/minim4l/info"))["data"]
      assert info["type"] == "partial"
      assert info["protected"] == false
      assert info["compressed"] == true
      assert info["folders"] == []
      assert info["repositories"] == []
      assert info["extra"] == %{}
    end

    test "a non-map extra is a 400", %{data_root: dr} do
      install("core_badextra", dr)

      conn =
        supervisor_call(:post, "/backups/new/partial", %{
          "addons" => ["core_badextra"],
          "extra" => "nope"
        })

      assert conn.status == 400
      assert body(conn)["message"] =~ "extra must be a dict"
    end
  end

  describe "DELETE /backups/{slug}" do
    test "removes the backup", %{data_root: dr} do
      install("core_delete", dr)
      slug = create_backup("core_delete")

      conn = supervisor_call(:delete, "/backups/#{slug}")
      assert conn.status == 200
      assert :error = Backups.get(slug)
    end

    test "unknown slug -> 404" do
      conn = supervisor_call(:delete, "/backups/nosuch")
      assert conn.status == 404
    end

    test "a default-role add-on is refused (403)" do
      conn = addon_call(:delete, "/backups/whatever", "whoever")
      assert conn.status == 403
    end
  end

  describe "POST /backups/reload" do
    test "rescans the backup dir and returns ok", %{data_root: dr} do
      install("core_reload", dr)
      slug = create_backup("core_reload")

      conn = supervisor_call(:post, "/backups/reload")
      assert conn.status == 200
      assert {:ok, _} = Backups.get(slug)
    end
  end

  # Audit A4. Upstream grants `/backups.*` to `ROLE_BACKUP` (security.py
  # L123-128) — the role exists for exactly this: a backup add-on driving the
  # surface on the user's behalf. Vagus held the whole family at
  # `supervisor_only/2`, so declaring `hassio_role: backup` bought nothing and
  # every such add-on saw a 403 where the real Supervisor answers.
  describe "tier: ROLE_BACKUP" do
    @backup_role %{hassio_api: true, hassio_role: "backup"}
    @manager_role %{hassio_api: true, hassio_role: "manager"}

    test "a backup-role add-on may list, create, read, download and delete",
         %{data_root: dr} do
      install("core_backup_role", dr)

      created =
        addon_call(:post, "/backups/new/partial", "core_backup_addon", @backup_role, %{
          "addons" => ["core_backup_role"]
        })

      assert created.status == 200
      slug = body(created)["data"]["slug"]

      assert addon_call(:get, "/backups", "core_backup_addon_2", @backup_role).status == 200
      assert addon_call(:get, "/backups/info", "core_backup_addon_3", @backup_role).status == 200

      assert addon_call(:get, "/backups/#{slug}/info", "core_backup_addon_4", @backup_role).status ==
               200

      assert addon_call(
               :get,
               "/backups/#{slug}/download",
               "core_backup_addon_5",
               @backup_role
             ).status == 200

      assert addon_call(:delete, "/backups/#{slug}", "core_backup_addon_6", @backup_role).status ==
               200

      assert :error = Backups.get(slug)
    end

    test "a manager-role add-on reaches it too — manager's list has /backups.* as well" do
      assert addon_call(:get, "/backups", "core_backup_manager", @manager_role).status == 200
    end

    test "the backup role does NOT leak into the manager surface" do
      assert addon_call(:get, "/store", "core_backup_scoped", @backup_role).status == 403
      assert addon_call(:get, "/mounts", "core_backup_scoped_2", @backup_role).status == 403
    end

    # `/.+/info` is `role_access[default]`, and it is checked before
    # `/backups.*` upstream as well — so the two info reads sit one tier lower
    # than the rest of the family. Pinned because it looks like a bug.
    test "the two /backups info reads are default-tier, deliberately" do
      plain = %{hassio_api: true, hassio_role: "default"}

      assert addon_call(:get, "/backups/info", "core_backup_default", plain).status == 200

      assert addon_call(:get, "/backups/nosuch/info", "core_backup_default_2", plain).status ==
               404

      assert addon_call(:get, "/backups", "core_backup_default_3", plain).status == 403
    end
  end
end
