defmodule Vagus.API.SupervisorOptionsTest do
  use ExUnit.Case, async: true

  alias Vagus.API.SupervisorOptions

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "vagus_test_supervisor_options_#{System.unique_integer([:positive])}.json"
      )

    on_exit(fn -> File.rm(path) end)
    %{path: path}
  end

  # An explicit :id (matching :name) rather than the {SupervisorOptions, opts}
  # shorthand - that shorthand's child_spec/1 always derives id:
  # SupervisorOptions, which would collide across the multiple
  # differently-named instances some of these tests start, and wouldn't be
  # stop_supervised!-able by name (mirrors token_store_test.exs).
  defp start_store(path, name \\ nil, extra \\ []) do
    name = name || :"supervisor_options_#{System.unique_integer([:positive])}"

    start_supervised!(%{
      id: name,
      start: {SupervisorOptions, :start_link, [[name: name, path: path] ++ extra]}
    })

    name
  end

  describe "put/2 + get/1 round-trip" do
    test "a posted field is readable back", %{path: path} do
      store = start_store(path)

      assert SupervisorOptions.get(store) == %{timezone: nil, country: nil, diagnostics: nil}

      assert :ok = SupervisorOptions.put(%{"timezone" => "Europe/Amsterdam"}, store)
      assert SupervisorOptions.timezone(store) == "Europe/Amsterdam"
      assert SupervisorOptions.get(store).timezone == "Europe/Amsterdam"
    end

    test "all three persisted fields round-trip together", %{path: path} do
      store = start_store(path)

      fields = %{"timezone" => "UTC", "country" => "NL", "diagnostics" => true}
      assert :ok = SupervisorOptions.put(fields, store)

      assert SupervisorOptions.get(store) == %{
               timezone: "UTC",
               country: "NL",
               diagnostics: true
             }
    end

    test "diagnostics: false persists distinctly from never-posted (nil)", %{path: path} do
      store = start_store(path)

      assert :ok = SupervisorOptions.put(%{"diagnostics" => false}, store)
      assert SupervisorOptions.get(store).diagnostics == false
    end

    test "unknown fields are ignored gracefully", %{path: path} do
      store = start_store(path)

      assert :ok =
               SupervisorOptions.put(
                 %{"timezone" => "UTC", "totally_unknown_field" => "nope"},
                 store
               )

      assert SupervisorOptions.timezone(store) == "UTC"
    end

    test "a put with none of the persisted keys is still :ok and changes nothing", %{path: path} do
      store = start_store(path)

      assert :ok = SupervisorOptions.put(%{"channel" => "beta"}, store)
      assert SupervisorOptions.get(store) == %{timezone: nil, country: nil, diagnostics: nil}
    end

    test "a later put only overrides the fields it carries", %{path: path} do
      store = start_store(path)

      assert :ok = SupervisorOptions.put(%{"timezone" => "UTC", "country" => "NL"}, store)
      assert :ok = SupervisorOptions.put(%{"country" => "US"}, store)

      assert SupervisorOptions.get(store) == %{
               timezone: "UTC",
               country: "US",
               diagnostics: nil
             }
    end
  end

  describe "file persistence across process restart (boot reload)" do
    test "a value posted before a restart is still there after, via a fresh server on the same path",
         %{path: path} do
      store = start_store(path, :persistence_test_supervisor_options_store)

      assert :ok =
               SupervisorOptions.put(
                 %{"timezone" => "Europe/Amsterdam", "country" => "NL", "diagnostics" => true},
                 store
               )

      stop_supervised!(store)
      start_supervised!({SupervisorOptions, name: store, path: path})

      assert SupervisorOptions.get(store) == %{
               timezone: "Europe/Amsterdam",
               country: "NL",
               diagnostics: true
             }
    end

    test "starting fresh against a nonexistent file has no persisted fields", %{path: path} do
      refute File.exists?(path)
      store = start_store(path)
      assert SupervisorOptions.get(store) == %{timezone: nil, country: nil, diagnostics: nil}
    end

    test "a corrupt/malformed-JSON file is treated like a missing one, and a later put repairs it",
         %{path: path} do
      :ok = File.mkdir_p(Path.dirname(path))
      File.write!(path, "not json { at all")

      store1 = ExUnit.CaptureLog.with_log(fn -> start_store(path) end) |> elem(0)
      assert SupervisorOptions.get(store1) == %{timezone: nil, country: nil, diagnostics: nil}

      assert :ok = SupervisorOptions.put(%{"timezone" => "UTC"}, store1)
      stop_supervised!(store1)

      store2 = start_store(path, :repair_test_supervisor_options_store)
      assert SupervisorOptions.timezone(store2) == "UTC"
    end
  end

  # W3 — the persisted file is not trusted verbatim on load: a wrongly-typed
  # field (hand-edited file, partial write) is dropped (nil), not passed
  # through to raise later inside GET /info.
  describe "decode discipline on load (W3)" do
    test "a wrong-typed field loads as nil, valid siblings still load, a warning is logged",
         %{path: path} do
      :ok = File.mkdir_p(Path.dirname(path))

      File.write!(
        path,
        Jason.encode!(%{"diagnostics" => "yes", "timezone" => "UTC", "country" => 123})
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          store = start_store(path)

          assert SupervisorOptions.get(store) == %{
                   timezone: "UTC",
                   country: nil,
                   diagnostics: nil
                 }
        end)

      assert log =~ "diagnostics"
      assert log =~ "country"
    end

    test "a non-map decoded value for a field is dropped, not raised on", %{path: path} do
      :ok = File.mkdir_p(Path.dirname(path))
      File.write!(path, Jason.encode!(%{"timezone" => %{"nested" => "map"}}))

      store = start_store(path)
      assert SupervisorOptions.timezone(store) == nil
    end

    test "a fully valid file round-trips through a fresh load unchanged", %{path: path} do
      :ok = File.mkdir_p(Path.dirname(path))

      File.write!(
        path,
        Jason.encode!(%{
          "timezone" => "Europe/Amsterdam",
          "country" => "NL",
          "diagnostics" => true
        })
      )

      store = start_store(path)

      assert SupervisorOptions.get(store) == %{
               timezone: "Europe/Amsterdam",
               country: "NL",
               diagnostics: true
             }
    end
  end

  describe "atomic persistence" do
    test "a put leaves the new contents and no temp sibling", %{path: path} do
      store = start_store(path)
      assert :ok = SupervisorOptions.put(%{"timezone" => "UTC"}, store)

      assert Jason.decode!(File.read!(path))["timezone"] == "UTC"
      refute File.exists?(path <> ".tmp")
    end

    test "a stale temp from an interrupted write does not block the next put", %{path: path} do
      File.write!(path <> ".tmp", "{\"timezone\": \"trunc")
      store = start_store(path)

      assert :ok = SupervisorOptions.put(%{"timezone" => "UTC"}, store)
      assert Jason.decode!(File.read!(path))["timezone"] == "UTC"
      refute File.exists?(path <> ".tmp")
    end

    test "a truncated file at start warns that the options were not loaded and still starts",
         %{path: path} do
      File.write!(path, ~s({"timezone": "UT))

      {store, log} = ExUnit.CaptureLog.with_log(fn -> start_store(path) end)

      assert log =~ "were not loaded"
      assert SupervisorOptions.get(store) == %{timezone: nil, country: nil, diagnostics: nil}
    end
  end

  describe "a write that fails" do
    # A directory squatting on the temp name fails the write for root too.
    defp block_writes(path) do
      File.mkdir_p!(path <> ".tmp")
      on_exit(fn -> File.rm_rf(path <> ".tmp") end)
    end

    defp put_quietly(store, fields) do
      {result, _log} = ExUnit.CaptureLog.with_log(fn -> SupervisorOptions.put(fields, store) end)
      result
    end

    test "is reported and the old options stay in force", %{path: path} do
      store = start_store(path)
      assert :ok = SupervisorOptions.put(%{"timezone" => "UTC"}, store)
      block_writes(path)

      fields = %{
        "timezone" => "Europe/Amsterdam",
        "feature_flags" => %{"app_drop_net_raw" => false}
      }

      assert {:error, _reason} = put_quietly(store, fields)

      assert SupervisorOptions.get(store).timezone == "UTC"
      assert SupervisorOptions.feature_flags(store)["app_drop_net_raw"] == true
    end

    test "is logged", %{path: path} do
      store = start_store(path)
      block_writes(path)

      {_result, log} =
        ExUnit.CaptureLog.with_log(fn -> SupervisorOptions.put(%{"timezone" => "UTC"}, store) end)

      assert log =~ "failed to persist"
    end

    test "an options path whose parent is a regular file is an error, not a crash", %{path: path} do
      File.write!(path, "")
      store = start_store(Path.join(path, "nested.json"))

      assert {:error, _reason} = put_quietly(store, %{"timezone" => "UTC"})
      assert SupervisorOptions.get(store).timezone == nil
    end

    test "a failed directory sync is reported but the new options are in force", %{path: path} do
      store = start_store(path, nil, sync_dir: fn _dir -> {:error, :eio} end)

      fields = %{
        "timezone" => "Europe/Amsterdam",
        "feature_flags" => %{"app_drop_net_raw" => false}
      }

      {result, log} =
        ExUnit.CaptureLog.with_log(fn -> SupervisorOptions.put(fields, store) end)

      assert result == {:error, {:not_durable, :eio}}
      assert log =~ "may not survive a power loss"
      refute log =~ "was not written to disk"

      assert SupervisorOptions.get(store).timezone == "Europe/Amsterdam"
      assert SupervisorOptions.feature_flags(store)["app_drop_net_raw"] == false

      on_disk = Jason.decode!(File.read!(path))
      assert on_disk["timezone"] == "Europe/Amsterdam"
      assert on_disk["feature_flags"]["app_drop_net_raw"] == false
      refute File.exists?(path <> ".tmp")

      restarted = start_store(path)
      assert SupervisorOptions.get(restarted).timezone == "Europe/Amsterdam"
      assert SupervisorOptions.feature_flags(restarted)["app_drop_net_raw"] == false
    end
  end

  describe "feature flags" do
    @app_flags ~w(app_drop_net_raw app_reduced_capabilities)
    @v2_flags ~w(supervisor_v2_api supervisor_websocket_v2_api)

    defp flags(store), do: SupervisorOptions.feature_flags(store)

    test "a new installation has the app capability flags on, the V2 ones off", %{path: path} do
      store = start_store(path)

      assert Map.take(flags(store), @app_flags) == Map.new(@app_flags, &{&1, true})
      assert Map.take(flags(store), @v2_flags) == Map.new(@v2_flags, &{&1, false})
      # Nothing is written until something is posted.
      refute File.exists?(path)
    end

    test "an existing installation keeps them off until set", %{path: path} do
      File.write!(path, Jason.encode!(%{"timezone" => "UTC"}))
      store = start_store(path)

      assert Enum.all?(Map.values(flags(store)), &(&1 == false))

      :ok = SupervisorOptions.put(%{"feature_flags" => %{"app_drop_net_raw" => true}}, store)
      assert flags(store)["app_drop_net_raw"]
      refute flags(store)["app_reduced_capabilities"]
    end

    test "a new installation's defaults are saved with the first post and survive a restart",
         %{path: path} do
      store = start_store(path, :flags_first)
      :ok = SupervisorOptions.put(%{"timezone" => "UTC"}, store)
      stop_supervised!(:flags_first)

      restarted = start_store(path, :flags_second)
      assert Map.take(flags(restarted), @app_flags) == Map.new(@app_flags, &{&1, true})
    end

    test "a flag turned off stays off across a restart", %{path: path} do
      store = start_store(path, :flags_off_first)
      :ok = SupervisorOptions.put(%{"feature_flags" => %{"app_drop_net_raw" => false}}, store)
      stop_supervised!(:flags_off_first)

      restarted = start_store(path, :flags_off_second)
      refute flags(restarted)["app_drop_net_raw"]
      assert flags(restarted)["app_reduced_capabilities"]
    end

    test "the V2 flags and malformed values are never stored", %{path: path} do
      File.write!(path, Jason.encode!(%{}))
      store = start_store(path)

      :ok =
        SupervisorOptions.put(
          %{"feature_flags" => %{"supervisor_v2_api" => true, "app_drop_net_raw" => "yes"}},
          store
        )

      assert Enum.all?(Map.values(flags(store)), &(&1 == false))
    end

    test "a hand-edited file's wrongly typed flags are dropped", %{path: path} do
      File.write!(path, Jason.encode!(%{"feature_flags" => %{"app_drop_net_raw" => "yes"}}))
      store = start_store(path)

      refute flags(store)["app_drop_net_raw"]
    end

    test "the read exits when the store is not running" do
      name = :"no_such_store_#{System.unique_integer([:positive])}"

      assert {:noproc, _} = catch_exit(SupervisorOptions.feature_flags(name))
    end
  end
end
