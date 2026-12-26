defmodule Vagus.API.Router do
  @moduledoc """
  The Supervisor-API emulator's HTTP surface.

  Pipeline order: body parsing, then `Vagus.API.Auth` (every request,
  including ones that end up 404ing, must authenticate — with one exemption
  that `Vagus.API.Auth` decides for itself, see below), then routing. Every response — success, honest no-op,
  honest error, the catch-all 404, or an exception raised anywhere in the
  pipeline (`use Plug.ErrorHandler`, `handle_errors/2` below) — goes out
  through `Vagus.API.Envelope` so a bare/default Plug response never leaks
  through unwrapped, except the four store-asset routes, which are
  intentionally raw (`image/png`/`text/plain`/`application/octet-stream`
  bytes, not a JSON envelope — that's the upstream wire shape).

  Endpoints cover the green surface Home Assistant Core's `hassio`
  integration actually calls (`docs/contract-2026.7.md` §3): the main/
  addon/stats coordinators' polled GETs, the one-time entry-setup calls
  (`supervisor/ping`, `core/options`, `supervisor/options`), and the
  non-scheduled-refresh extras (`reload_updates`, `store/reload`), plus
  (P4) the non-polled network-interface/host-action routes. Most response
  data still comes from the plain-function `Vagus.API.StaticData` seam;
  `os/info`, `host/info`, `network/info`, and the network-interface/host
  routes instead call through `Vagus.Backend` (`network/0`, `host/0`,
  `os/0`) to a real host-management backend — see that module and
  `Vagus.Backend.{Network,Host,OS}` for the behaviours/selection.
  """

  use Plug.Router
  use Plug.ErrorHandler

  require Logger

  alias Vagus.Addon.{Availability, OptionsSchema, Ports, Store, StoreView}
  alias Vagus.Addon.Backend.Native
  alias Vagus.Addon.Store.Assets
  alias Vagus.API.{AdminPanel, Envelope, Refusal, StaticData, SupervisorOptions, Tiers}
  alias Vagus.App
  alias Vagus.App.Policy
  alias Vagus.Backend
  alias Vagus.Backups
  alias Vagus.Core.{ConfigCheck, Lifecycle, Supported, TokenStore, Versions}
  alias Vagus.Jobs
  alias Vagus.Runtime.{Engine, Logs, Stats}

  alias Vagus.API.Models.{
    AccessPoint,
    AccessPointList,
    AddonsList,
    AvailableUpdates,
    CoreStats,
    DatadiskList,
    HardwareInfo,
    HomeAssistantInfo,
    HostDisksUsage,
    HostInfo,
    JobsInfo,
    MountsInfo,
    NetworkInfo,
    NetworkInterface,
    OSInfo,
    ResolutionInfo,
    RootInfo,
    StoreInfo,
    SupervisorInfo
  }

  # Supervisor-API payloads are all tiny (options posts, network configure);
  # `Plug.Parsers`' 8MB default would let an unauthenticated caller (auth
  # runs after parsing) pressure a 1GB device's memory just by posting a
  # huge body.
  #
  # `pass: ["*/*"]` so a body whose content-type has no parser is skipped,
  # not rejected with 415. Core's Supervisor client (`aiohasupervisor` via
  # aiohttp) sends bodyless action POSTs — e.g. `supervisor/update` during
  # entry setup while not yet onboarded — with `Content-Type:
  # application/octet-stream, Content-Length: 0`. Without a pass-through the
  # parser 415s before routing, and `aiohasupervisor` maps the non-400 to a
  # generic error, so `hassio` never sees the route's honest 400 ("no update
  # available") and wedges in ConfigEntryNotReady. The real Supervisor
  # (aiohttp server) tolerates these, so we must too.
  #
  # No `:multipart` parser here (B1 fix). An earlier revision carved out a
  # 256MB multipart `length:` override on this same router-wide plug, which
  # runs BEFORE `Vagus.API.Auth` — so an unauthenticated multipart POST to
  # ANY path would spool up to 256MB to disk with no token at all,
  # exhausting a 1GB device's disk/FDs under concurrent requests (exactly
  # the memory-pressure attack the 64KB default below exists to prevent).
  # `POST /backups/new/upload` is the one route that legitimately needs a
  # large multipart body (a backup tar); it now parses its own still-unread
  # body itself, route-locally, AFTER `Vagus.API.Auth` and the
  # supervisor-only check have both run (see `handle_backup_upload/1`'s
  # `parse_multipart/1`). Every other multipart POST — including a
  # non-supervisor caller hitting this same route — passes through here
  # completely unread (`pass: ["*/*"]` below), so it's never spooled to disk
  # pre-auth.
  @body_limit 65_536

  @doc "The largest request body this router reads, in bytes."
  @spec body_limit() :: pos_integer()
  def body_limit, do: @body_limit

  plug(Plug.Parsers,
    parsers: [:json, :urlencoded],
    pass: ["*/*"],
    json_decoder: Jason,
    length: @body_limit
  )

  # `Vagus.API.Auth` authenticates every request, with exactly one exemption
  # that it decides for itself: GET of an add-on's icon/logo. That carve-out
  # lives in `Vagus.API.Auth.unauthenticated?/1` — deliberately NOT in a
  # pre-auth plug here setting a flag for Auth to honor, because a flag is a
  # channel any plug could write, and B1's lesson is that a pre-auth plug
  # doing more than it must is where this router got burned before. Nothing
  # in this module can cause a request to skip authentication.
  #
  # The exemption is upstream contract, not a choice: Core's proxy forwards
  # those GETs with NO Authorization header at all (`PATHS_NO_AUTH` in
  # `homeassistant/components/hassio/http.py` — when it matches, the branch
  # short-circuits before the header is set, for admins too), and Supervisor
  # skips its own middleware for them (`no_security_check` splices in
  # `_V1_FRONTEND_PATHS`, i.e. `|/(store/)?addons/<RE_SLUG>/(logo|icon)` —
  # reading its literal alternatives alone will mislead you). Requiring a
  # token here adds no security, since the proxy has none to attach; it just
  # permanently breaks every add-on's icon in the frontend.
  plug(Vagus.API.Auth)
  plug(:match)
  plug(:dispatch)

  # `Plug.Parsers.ParseError` (malformed JSON body) gets its own honest
  # message; anything else falls back to the status `Plug.ErrorHandler`
  # already resolved onto `conn` (`Plug.Exception.status/1`, defaulting to
  # 500) with a generic message — never a bare Plug-rendered error body.
  @impl Plug.ErrorHandler
  def handle_errors(conn, %{reason: %Plug.Parsers.ParseError{}}) do
    Envelope.send_error(conn, "invalid JSON body", 400)
  end

  # Audit E5/H3: a body over the 64KB `Plug.Parsers` limit above raises
  # `Plug.Parsers.RequestTooLargeError` (`deps/plug/lib/plug/parsers.ex`,
  # `plug_status: 413`), so `Plug.Exception.status/1` already resolves the
  # right status onto `conn` — but without this clause it fell through to the
  # generic one below and answered 413 with the message "internal server
  # error", which is simply false. Never echo the caller's declared/actual
  # byte count into the message (phase 5's lesson: an error message is a leak
  # channel) — contrast aiohttp's own 413 body upstream, which does state
  # both; `Vagus.API.IngressProxy`'s own 413 (`send_plain/3`, phase 7) keeps
  # the same static-message discipline for the same reason.
  def handle_errors(conn, %{reason: %Plug.Parsers.RequestTooLargeError{}}) do
    Envelope.send_error(conn, "request body too large", 413)
  end

  def handle_errors(conn, %{reason: _reason}) do
    Envelope.send_error(conn, "internal server error", conn.status || 500)
  end

  # Function plug (see the comment above its position in the pipeline). Only
  # a GET against exactly `["addons", slug, "icon"|"logo"]` or `["store",
  # "addons", slug, "icon"|"logo"]` sets the bypass; everything else — a
  # different method on the same path, changelog/documentation, any other
  # route — falls through untouched to `Vagus.API.Auth`.

  # -- Main coordinator (5 min) + one-time setup GETs -----------------------

  # `homeassistant` and `timezone` are live-overlaid over
  # `StaticData.root_info/0`'s compile-time defaults (audit G5/D1):
  # upstream reads the identical `homeassistant` attribute for both this
  # endpoint and `GET core/info`'s `version`, so serving `/info` from a
  # separate static constant let the two disagree mid-request (observed
  # live, 2026-07-29). `timezone` is `Vagus.API.SupervisorOptions`' persisted
  # value from `POST supervisor/options` (audit E5), falling back to
  # StaticData's `"UTC"` default when nothing has been posted yet.
  get "/info" do
    static = StaticData.root_info()

    attrs =
      static
      |> Map.put(:homeassistant, live_homeassistant_version(static[:homeassistant]))
      |> merge_present(%{timezone: SupervisorOptions.timezone()})

    Envelope.send_ok(conn, RootInfo.build!(attrs))
  end

  # `timezone`/`country`/`diagnostics` are `Vagus.API.SupervisorOptions`'
  # persisted values from `POST supervisor/options` (audit E5) — everywhere
  # else this endpoint still serves `StaticData.supervisor_info/0`'s Phase 2
  # statics. `merge_present/2` only overlays a field when the persisted
  # value is non-nil, so a field never posted stays exactly the static
  # default (`nil` for all three today).
  get "/supervisor/info" do
    attrs =
      StaticData.supervisor_info()
      |> merge_present(SupervisorOptions.get())
      |> Map.put(:feature_flags, SupervisorOptions.feature_flags())

    Envelope.send_ok(conn, SupervisorInfo.build!(attrs))
  end

  # `version`/`version_latest`/`update_available` come from `Vagus.Core.Versions`
  # (CL-P3-T2) — real state seeded by boot adoption / kept current by
  # `update/2` — and `watchdog` from the persisted `Vagus.Core.TokenStore`
  # option (CW-P0-T3, so a `POST core/options {"watchdog": bool}` toggle
  # round-trips honestly). `port`/`ssl` are live too, but sourced inside
  # `StaticData.core_info/0` itself (from `Vagus.Core.HttpConfig`, what Core
  # reports over the Supervisor↔Core socket); every other field is still
  # that function's Phase 2 static value.
  # `HomeAssistantInfo` declares both `version` and
  # `version_latest` nullable, so a not-yet-adopted/offline `nil` from
  # `Versions` is a valid response, not a fallback case.
  get "/core/info" do
    server = core_versions_server()

    attrs =
      Map.merge(StaticData.core_info(), %{
        version: Versions.installed(server),
        version_latest: Versions.latest(server),
        update_available: Versions.update_available?(server),
        watchdog: TokenStore.get_watchdog()
      })

    Envelope.send_ok(conn, HomeAssistantInfo.build!(attrs))
  end

  get "/os/info" do
    Envelope.send_ok(conn, OSInfo.build!(Backend.os().info()))
  end

  # Storage page's Move-data-disk dialog (CW survey P1) — honestly empty,
  # see the model's moduledoc. supervisor_only: upstream allows
  # `/os/(?!datadisk/wipe).+` to manager-role+ only, same tier note as
  # /host/disks/default/usage above.
  get "/os/datadisk/list" do
    supervisor_only(conn, fn ->
      Envelope.send_ok(conn, DatadiskList.build!(%{devices: [], disks: []}))
    end)
  end

  # Real OS/firmware update (build-order #4): fresh feed check → verified
  # streaming download → fwup A/B upgrade → graceful reboot, via
  # `Vagus.OS.Updater` behind `Backend.os().update/1`. No handler-level
  # guard: `Vagus.API.Tiers`' `{["os", :+], :manager}` mirrors upstream's
  # `role_access[manager]` `/os/(?!datadisk/wipe).+` exactly (verified
  # against security.py 2026-08-04). Same job-wrapping shape as
  # `run_core_update/2`; the job name mirrors upstream's
  # `os_manager_update` (note: Core's OS update entity does NOT subscribe
  # to job progress — unlike core/add-on updates it has no PROGRESS
  # feature and is driven purely by `/os/info`'s version fields — so the
  # job exists for `/jobs` observability, not the UI progress bar).
  post "/os/update" do
    os_update_action(conn)
  end

  get "/host/info" do
    Envelope.send_ok(conn, HostInfo.build!(Backend.host().info()))
  end

  # Storage page breakdown chart + backup-settings UI (CW survey P1).
  # `max_depth` query param defaults to 1 like upstream; a non-integer
  # value falls back rather than erroring (upstream behavior).
  # supervisor_only: upstream's security middleware allows this path to
  # manager-role add-ons and Core only (`/host/.+` is NOT in the
  # default-role table) — Vagus's v1 equivalent of that tier is the
  # supervisor gate, same call the /backups routes made.
  get "/host/disks/default/usage" do
    conn = fetch_query_params(conn)

    # Clamped: the frontend asks for 3; deeper nesting only inflates the
    # JSON (sizes are full-recursive regardless — see DiskBreakdown).
    max_depth =
      case Integer.parse(Map.get(conn.query_params, "max_depth", "1")) do
        {depth, _rest} when depth > 0 -> min(depth, 8)
        _other -> 1
      end

    supervisor_only(conn, fn ->
      read = fn -> host_disk_breakdown().usage(max_depth: max_depth) end
      respond = &Envelope.send_ok(conn, HostDisksUsage.build!(&1))
      bounded_read(conn, :disk_usage, "Disk usage was not read in time", read, respond)
    end)
  end

  # Only for a read: the task doing it is killed at the deadline, which is
  # safe because a read leaves nothing half done. The usage walk has no bound
  # of its own: it is as long as the tree is large.
  #
  # 400 with a sentence, as the router's other timeouts answer
  # (`:health_timeout`, `:install_timeout`).
  defp bounded_read(conn, name, timeout_message, read, respond) do
    case Vagus.BoundedCall.run(fn -> {:read, read.()} end, handler_deadline(name)) do
      {:read, value} ->
        respond.(value)

      {:error, :attempt_timeout} ->
        Envelope.send_error(conn, timeout_message, 400)

      {:error, {:exit, reason}} ->
        fail_as_task_did(reason)
    end
  end

  # A task's raise, throw or exit, raised again here as the same kind, so the
  # caller's answer and the crash log are what they were without the task.
  defp fail_as_task_did({%{__exception__: true} = exception, stacktrace})
       when is_list(stacktrace),
       do: reraise(exception, stacktrace)

  defp fail_as_task_did({{:nocatch, value}, stacktrace}) when is_list(stacktrace),
    do: :erlang.raise(:throw, value, stacktrace)

  defp fail_as_task_did(reason), do: exit(reason)

  # A minute under the largest timeout a call over the Core WebSocket proxy
  # may declare (900 s, `Vagus.API.CoreProxy.WSDispatch`): a caller that waits
  # that long gets this answer, and its slot is free before its own timer fires.
  @handler_deadlines %{disk_usage: 840_000}

  # Tests shorten these by name; production never sets the key.
  defp handler_deadline(name) do
    :vagus
    |> Application.get_env(:handler_deadlines, %{})
    |> Map.get(name, Map.fetch!(@handler_deadlines, name))
  end

  defp host_disk_breakdown,
    do: Application.get_env(:vagus, :host_disk_breakdown, Backend.Host.DiskBreakdown)

  # Settings → Hardware → "All hardware" dialog (CW survey P1). Plain
  # token auth, NO supervisor gate: upstream's default-role pattern
  # (`/.+/info`) admits any API-enabled add-on here — parity, not an
  # oversight.
  get "/hardware/info" do
    Envelope.send_ok(conn, HardwareInfo.build!(Backend.Host.Hardware.info()))
  end

  # Not an upstream route: the USB inventory (`Vagus.Devices`), with serials
  # and the device nodes a container can be handed. Core-only, like every
  # route Vagus adds rather than mirrors.
  get "/hardware/devices" do
    supervisor_only(conn, fn ->
      Envelope.send_ok(conn, %{devices: Vagus.Devices.list()})
    end)
  end

  get "/network/info" do
    Envelope.send_ok(conn, NetworkInfo.build!(Backend.network().info()))
  end

  # -- Network per-interface (P4-T3, not in the polled green surface —
  # frontend-triggered network settings pages) ------------------------------

  get "/network/interface/:ifname/info" do
    case Backend.network().interface_info(ifname) do
      {:ok, attrs} -> Envelope.send_ok(conn, NetworkInterface.build!(attrs))
      {:error, reason} -> network_interface_error(conn, ifname, reason)
    end
  end

  get "/network/interface/:ifname/accesspoints" do
    case Backend.network().access_points(ifname) do
      {:ok, access_points} ->
        attrs = %{accesspoints: Enum.map(access_points, &AccessPoint.build!/1)}
        Envelope.send_ok(conn, AccessPointList.build!(attrs))

      {:error, reason} ->
        network_interface_error(conn, ifname, reason)
    end
  end

  # No timeout here, and none in `VintageNet.configure/2`, which ends in a
  # `:gen_statem.call/2`. As read in vintage_net 0.13.13, the interface
  # answers that call before it reconfigures, and the reconfigure runs on its
  # own timers. The exception read there is the `:reconfiguring` state, which
  # has no clause for the call: the interface process would crash and this
  # handler exit with it.
  post "/network/interface/:ifname/update" do
    case Backend.network().configure(ifname, conn.body_params) do
      :ok -> Envelope.send_ok(conn, %{})
      {:error, reason} -> network_interface_error(conn, ifname, reason)
    end
  end

  # Shared by the three /network/interface routes. `:not_found` is
  # upstream's APINotFound (unknown name, or `default` with no primary
  # interface) — its 404 message verbatim; any other reason is a plain
  # 400. Must stay ONE shared helper rather than inline clauses: the
  # compile-time-selected backend can be narrower than the `@callback`
  # union (HostStub's `interface_info/1` only ever errors `:not_found`),
  # and an inline clause for the other shape would then be provably dead
  # under `--warnings-as-errors` on that build.
  defp network_interface_error(conn, ifname, :not_found) do
    Envelope.send_error(conn, "Interface #{ifname} does not exist", 404)
  end

  defp network_interface_error(conn, _ifname, message) do
    Envelope.send_error(conn, message, 400)
  end

  # -- Host actions (P4-T4) --------------------------------------------------
  #
  # The ok envelope is sent BEFORE the actual reboot/shutdown call — Core
  # expects the HTTP response before the box goes down. `Task.start/1`
  # decouples the side effect from this request's process entirely (rather
  # than calling it inline right after `send_ok`) so a real target reboot,
  # which may never return, can't be mistaken for blocking the response.
  #
  # The decoupled task now runs the graceful container-stop sequence
  # (`Vagus.Host.Shutdown`, up to ~5 min) before the box drops. `Task.start/1`
  # is unlinked and unsupervised, so nothing times it out or takes the
  # request process down with it — clients polling after the 200 see a live
  # API until the end, matching upstream Supervisor UX.
  post "/host/reboot" do
    conn = Envelope.send_ok(conn, %{})
    Task.start(fn -> run_host_action(:reboot, fn -> Backend.host().reboot() end) end)
    conn
  end

  post "/host/shutdown" do
    conn = Envelope.send_ok(conn, %{})
    Task.start(fn -> run_host_action(:shutdown, fn -> Backend.host().shutdown() end) end)
    conn
  end

  # Wire path is "store", NOT "/store/info" (§3, §20). Backed by the live
  # `Vagus.Addon.Store` catalog (§A1 store routes) — honestly empty until a
  # repository is configured + `POST /store/reload` fetches it.
  get "/store" do
    Envelope.send_ok(conn, StoreInfo.build!(store_info_data()))
  end

  get "/store/addons" do
    Envelope.send_ok(conn, %{addons: store_addon_summaries()})
  end

  get "/store/addons/:slug" do
    case Store.get(slug) do
      {:ok, entry} ->
        installed = installed_entry(slug)

        Envelope.send_ok(
          conn,
          StoreView.detail(
            slug,
            entry,
            installed?(installed),
            installed_version(installed),
            long_description(slug)
          )
        )

      :error ->
        Envelope.send_error(conn, "Addon #{slug} does not exist in the store", 404)
    end
  end

  # The install gate's verdict without the install: 200 with empty data when
  # the app can run here, else the same 400 reason an install would get.
  get "/store/addons/:slug/availability" do
    case Store.get(slug) do
      {:ok, %{config: config}} ->
        case Availability.check(%{config | slug: slug}) do
          {true, nil} -> Envelope.send_ok(conn, %{})
          {false, reason} -> Envelope.send_error(conn, reason, 400)
        end

      :error ->
        Envelope.send_error(conn, "Addon #{slug} does not exist in the store", 404)
    end
  end

  # -- Store repositories (issue #5) ------------------------------------------
  #
  # The frontend's Apps → ⋮ → Repositories dialog. `store_repositories/0`
  # (below, shared with `GET /store`) is already the wire's 5-key
  # `Repository` shape — unlike every other GET here, upstream's `data` for
  # the list route is a **bare array**, not a map wrapping one; `Envelope.ok/1`
  # accepts a list for exactly this reason (see its own comment).
  #
  # Every mutation funnels through `Vagus.Addon.Store`'s single reload mutex
  # (`add_repository/2`, `remove_repository/2`, `repair_repository/2` — see
  # that module's moduledoc): a contended mutex is `{:error, :busy}`, mapped
  # to 409 by `send_store_busy/1` below, same "second caller doesn't queue"
  # shape as `send_core_lifecycle_error/2`.
  get "/store/repositories" do
    Envelope.send_ok(conn, store_repositories())
  end

  get "/store/repositories/:slug" do
    case Enum.find(store_repositories(), &(&1.slug == slug)) do
      nil -> repository_not_found(conn, slug)
      repository -> Envelope.send_ok(conn, repository)
    end
  end

  # Body schema is `{"repository": str}`, PREVENT_EXTRA (C5 convention) — a
  # missing key and a non-string value both read as "no valid repository
  # format!", upstream's own wording for a candidate that never reaches
  # `RepositorySpec.parse/1` (D8: message-only envelope, no separate
  # "required key" wording).
  @store_add_repository_keys ~w(repository)

  post "/store/repositories" do
    case validate_add_repository(conn.body_params) do
      {:ok, repository} ->
        case Store.add_repository(repository) do
          :ok ->
            Envelope.send_ok(conn, %{})

          {:error, {:duplicate, url}} ->
            Envelope.send_error(conn, "Can't add #{url}, already in the store", 409)

          {:error, :invalid_format} ->
            Envelope.send_error(conn, "No valid repository format!", 400)

          {:error, :repo_limit} ->
            Envelope.send_error(conn, "Repository limit reached", 400)

          {:error, {:invalid_repository, url}} ->
            Envelope.send_error(conn, "#{url} is not a valid add-on repository", 400)

          {:error, :busy} ->
            send_store_busy(conn)
        end

      {:error, message} ->
        Envelope.send_error(conn, message, 400)
    end
  end

  delete "/store/repositories/:slug" do
    case Store.remove_repository(slug) do
      :ok ->
        Envelope.send_ok(conn, %{})

      {:error, :not_found} ->
        repository_not_found(conn, slug)

      {:error, :builtin} ->
        Envelope.send_error(conn, "Can't remove built-in repositories!", 400)

      {:error, {:in_use, source}} ->
        Envelope.send_error(
          conn,
          "Can't remove '#{source}'. It's used by installed add-ons",
          400
        )

      {:error, :busy} ->
        send_store_busy(conn)
    end
  end

  # Vagus holds no git checkout to repair — a repair *is* a full reload
  # (`Store.repair_repository/2`'s moduledoc, D7) — so the only honest failure
  # once the slug is known is "this reload still couldn't bring it down".
  post "/store/repositories/:slug/repair" do
    case Store.repair_repository(slug) do
      :ok ->
        Envelope.send_ok(conn, %{})

      {:error, :not_found} ->
        repository_not_found(conn, slug)

      {:error, {:fetch_failed, reason}} ->
        Envelope.send_error(
          conn,
          "Repository #{slug} could not be fetched: #{inspect(reason)}",
          400
        )

      {:error, :busy} ->
        send_store_busy(conn)
    end
  end

  # -- Store assets: icon/logo/changelog/documentation (P2-A P4) ------------
  #
  # icon/logo are unauthenticated (see `Vagus.API.Auth.unauthenticated?/1` —
  # plug pipeline) and mirror upstream's exact absent-asset shape — 400 +
  # `application/octet-stream`, not a JSON envelope and not a 404. Neither
  # handler touches `conn.assigns.caller`: the pre-auth plug never resolves
  # one, so reading it here would crash instead of deny.
  #
  # changelog/documentation stay behind normal auth (`supervisor_only/2`) but
  # are ALWAYS 200, even when absent — upstream's own comment is "Frontend
  # can't handle error response here, need to return 200 and error as text
  # for now". Matching each shape exactly is the point: a "consistent"
  # implementation would break one of the two frontends.
  #
  # Both the `/store/addons/...` and legacy `/addons/...` forms resolve the
  # same way: installed add-ons are recorded under the STORE slug
  # (`handle_install` rewrites `config.slug` before persisting), so whichever
  # form the request uses, `slug` is already a store slug and `Store.get/1`
  # is the exact lookup — no scanning, no repo guessing.
  get("/store/addons/:slug/icon", do: send_image_asset(conn, slug, :icon))
  get("/store/addons/:slug/logo", do: send_image_asset(conn, slug, :logo))
  get("/addons/:slug/icon", do: send_image_asset(conn, slug, :icon))
  get("/addons/:slug/logo", do: send_image_asset(conn, slug, :logo))

  get("/store/addons/:slug/changelog", do: send_text_asset(conn, slug, :changelog))
  get("/store/addons/:slug/documentation", do: send_text_asset(conn, slug, :documentation))
  get("/addons/:slug/changelog", do: send_text_asset(conn, slug, :changelog))
  get("/addons/:slug/documentation", do: send_text_asset(conn, slug, :documentation))

  # Wire path is "mounts", NOT "/mounts/info" (§3, §20).
  get "/mounts" do
    Envelope.send_ok(conn, MountsInfo.build!(StaticData.mounts_info()))
  end

  # Not polled on a timer by Core's coordinator (populated once at entry
  # setup via SupervisorIssues.async_update(), then kept current by WS
  # events) — still a real GET route, implemented the same way.
  get "/resolution/info" do
    Envelope.send_ok(conn, ResolutionInfo.build!(StaticData.resolution_info()))
  end

  # Backed by the real registry (audit B2 — this was a static empty list).
  # Declared before `GET /jobs/:uuid` below, or "info" would match as a uuid.
  get "/jobs/info" do
    Envelope.send_ok(conn, JobsInfo.build!(Jobs.info(jobs_server())))
  end

  # `GET /jobs/{uuid}` — the REST tree shape (`as_dict()` minus `parent_id`
  # plus `child_jobs`, contract §7). Audit B1: this was a live 404 while the
  # backup routes handed out job ids that pointed here.
  get "/jobs/:uuid" do
    case Jobs.tree(uuid, jobs_server()) do
      {:ok, tree} -> Envelope.send_ok(conn, tree)
      :error -> Envelope.send_error(conn, "Job does not exist", 404)
    end
  end

  # Upstream refuses to delete a job that is still running (`api/jobs.py`).
  delete "/jobs/:uuid" do
    case Jobs.delete(uuid, jobs_server()) do
      :ok -> Envelope.send_ok(conn, %{})
      {:error, :not_done} -> Envelope.send_error(conn, "Job #{uuid} is not done!", 400)
      {:error, :not_found} -> Envelope.send_error(conn, "Job does not exist", 404)
    end
  end

  # `ignore_conditions` is optional in upstream's schema; absent means "change
  # nothing". Stored + echoed only — see `Vagus.Jobs`'s moduledoc.
  post "/jobs/options" do
    case Map.get(conn.body_params, "ignore_conditions") do
      nil ->
        Envelope.send_ok(conn, %{})

      conditions ->
        case Jobs.set_ignore_conditions(conditions, jobs_server()) do
          :ok ->
            Envelope.send_ok(conn, %{})

          {:error, :invalid} ->
            Envelope.send_error(conn, "ignore_conditions must be a list of strings", 400)
        end
    end
  end

  post "/jobs/reset" do
    :ok = Jobs.reset(jobs_server())
    Envelope.send_ok(conn, %{})
  end

  # -- Addon coordinator (15 min) -------------------------------------------

  # Backed by `Vagus.App` (not `StaticData`, unlike most other GETs
  # here) — the installed-addon list a `POST .../install` grows and a
  # `POST .../uninstall` shrinks. Each entry reuses `Vagus.Addon.Info.render/4`
  # (the `GET /addons/{slug}/info` shape, a superset of the wire's
  # `InstalledAddon`) rather than a separate summary builder — `AddonsList`
  # only pins the outer `addons` key (`Vagus.API.Model`), so the extra fields
  # are harmless. Honestly empty with no add-ons installed.
  #
  # …with three exceptions, stripped in `addon_list_entry/1`: the superset was
  # NOT harmless for `options`, `ingress_entry` and `ingress_url` (audit A7).
  get "/addons" do
    addons = Enum.map(App.list(), &addon_list_entry/1)
    Envelope.send_ok(conn, AddonsList.build!(%{addons: addons}))
  end

  # Add-on info (§A1; `supervisor/api/apps.py` `info_data`). Core's hassio
  # discovery fetches this for a discovery message's provider slug to resolve
  # the add-on name before creating the config flow. Readable by the supervisor
  # (Core) for any slug, and by an add-on for itself (`self` or its own slug).
  #
  # `GET /addons/self/info` resolves through `resolve_info_slug/2` to the
  # caller's own slug and hits this same clause, so an ingress add-on reading
  # its own info gets its resolved dynamic `ingress_port` back exactly the way
  # `bashio::addon.ingress_port` expects (§B3.2 fact 5) — no separate path
  # needed for the self-read case.
  #
  # The admin panel's (`Vagus.API.AdminPanel`) `ingress_url` embeds the
  # per-boot admin token — a bearer capability for the device's SSH private
  # key — so its info is supervisor-only: `Vagus.API.Tiers`'
  # `["addons", "vagus", "info"]` row refuses every app token, `self` cannot
  # resolve to it, and an app reads only its own. Gating on `:supervisor`
  # costs the frontend nothing: Core's `HassIO.send_command` proxies every WS
  # `supervisor/api` call with `$SUPERVISOR_TOKEN`, so even a non-admin Home
  # Assistant user's read arrives here as `:supervisor` (Core whitelists
  # `/addons/*/info` in `WS_NO_ADMIN_ENDPOINTS`, which is why this must not
  # require more than that).
  get "/addons/:slug/info" do
    addon_info(conn, slug, conn.assigns.caller)
  end

  defp addon_info(conn, slug, caller) do
    with {:ok, resolved} <- resolve_info_slug(slug, caller),
         {:ok, %{config: config, state: state} = entry} <- App.info(resolved) do
      # Audit A8 — "User options may contain secrets". The rule lives in
      # `Vagus.API.Tiers` because its false branch is unreachable from here;
      # see that function's doc.
      options =
        if Tiers.expose_options?(conn.assigns.caller, conn.assigns.tier, resolved),
          do: live_options(entry),
          else: %{}

      settings =
        entry
        |> info_settings()
        |> Map.put(:long_description, long_description(resolved))
        |> admin_token(resolved)

      Envelope.send_ok(conn, Vagus.Addon.Info.render(config, state, options, settings))
    else
      {:error, :forbidden} -> refuse(conn, :not_this_app)
      _ -> uninstalled_addon_info(conn, slug)
    end
  end

  defp admin_token(settings, slug) do
    if slug == AdminPanel.slug(), do: AdminPanel.info_settings(settings), else: settings
  end

  # V1's legacy store fallback. `GET /addons/{slug}/info` is the ONLY call the
  # frontend makes when you open an add-on page — from the store listing too
  # (`_addonTapped` navigates to `/config/app/{slug}/info?store=true`, and
  # `ha-config-app-dashboard._loadAddon` fetches this endpoint and shows an
  # error screen if it fails). Upstream serves that by registering a shim on
  # the V1 route only (`api/__init__.py::apps_app_info`): installed add-ons get
  # the normal info, `APIAppNotInstalled` falls through to the store's detail
  # payload with `state` and `options` grafted on, and a slug in neither still
  # 404s. The V2 `/apps/{slug}/info` route keeps the strict behaviour.
  #
  # Without this an uninstalled store add-on's page is an "Error loading app"
  # screen — every card in the store is unclickable.
  #
  # No new exposure for a default-role add-on caller: `options` here is the
  # store config's *defaults* out of `config.yaml`, not another add-on's saved
  # user options (those live in `State` and only the installed branch reads
  # them).
  defp uninstalled_addon_info(conn, slug) do
    case Store.get(slug) do
      {:ok, %{config: config} = entry} ->
        detail =
          slug
          |> StoreView.detail(entry, false, nil, long_description(slug))
          |> Map.merge(%{"state" => "unknown", "options" => config.options})

        Envelope.send_ok(conn, detail)

      :error ->
        Envelope.send_error(conn, "Add-on #{slug} does not exist", 404)
    end
  end

  # An add-on reads its own effective (merged + schema-validated) options
  # (§A3.4 / `supervisor/api/apps.py` `options_config`) — bashio's
  # `bashio::config`/`bashio::addon.config` fetch this once and cache it. Only
  # `self` is permitted (the real handler 403s any other slug); `self` resolves
  # to the calling add-on. The effective options are exactly what
  # the app's start wrote to its `/data/options.json`.
  #
  # `Vagus.API.Tiers`' `subject: :self` row refuses another app's slug first.
  # An app's own slug written out passes that row and is refused here.
  get "/addons/:slug/options/config" do
    cond do
      slug != "self" ->
        refuse(conn, :self_only)

      match?({:addon, _}, conn.assigns.caller) ->
        {:addon, %{slug: caller_slug}} = conn.assigns.caller

        # Upstream answers `app.schema.validate(app.options)` — the same live
        # merge, validated — not a file read, so an add-on calling
        # `bashio::config` sees an option saved while it was running rather
        # than the snapshot it booted with.
        case App.info(caller_slug) do
          {:ok, %{config: config} = entry} ->
            case OptionsSchema.validate(config.schema, live_options(entry)) do
              {:ok, options} ->
                Envelope.send_ok(conn, options)

              {:error, _reason} ->
                Envelope.send_error(conn, "Invalid configuration data for the app", 400)
            end

          :error ->
            Envelope.send_error(conn, "Invalid configuration data for the app", 400)
        end

      true ->
        Envelope.send_error(conn, "Self is not an App", 400)
    end
  end

  # -- Addon lifecycle (M4-P3-T1; §A1.1) -------------------------------------
  #
  # Install/update are supervisor-only (Core drives them from the frontend's
  # addon dashboard) — a non-supervisor caller gets a 403 from
  # `Vagus.API.Tiers` before any app or `Store` call. Upstream would admit
  # `ROLE_MANAGER`; stricter is fine and these keep the tier they shipped
  # with.
  #
  # start/stop/restart/uninstall/options additionally admit the literal slug
  # `self`, matching upstream's `api_bypass` (`security.py` L97) — an add-on
  # may manage *itself*, never another. See `lifecycle_action/3`.

  # Store slug is rewritten onto the parsed config (a store entry's own
  # `config.slug` is the add-on's bare slug, e.g. "mosquitto"; installed
  # add-ons run under the store slug, e.g. "core_mosquitto" — see
  # `Vagus.Addon.Store`'s moduledoc) before `App.install/1` builds the
  # container spec from it and records it as installed-but-stopped (a
  # freshly-installed add-on isn't started yet).
  post "/store/addons/:slug/install" do
    handle_install(conn, slug)
  end

  # Legacy alias some Supervisor-API clients use instead of the `/store/...`
  # path for the same action.
  post "/addons/:slug/install" do
    handle_install(conn, slug)
  end

  # `POST .../update` can run for minutes — pulling an add-on image on a slow
  # device, then stopping/recreating the container. Wrapped in an
  # `addon_manager_update` job either way (see `run_addon_update/2`):
  # `background: true` returns `{job_id}` immediately. The sync path holds the
  # request until `App.update/2` returns: that call has no timeout, and each
  # step the app's process runs for it has a deadline (`Vagus.App.Policy`).
  # Bandit's `read_timeout` is not a bound: it times reads from the client,
  # not a handler.
  post "/store/addons/:slug/update" do
    handle_update(conn, slug)
  end

  # Upstream registers this route and its handler never reads the version
  # segment — it always updates to whatever the store currently advertises.
  # Matching the quirk beats inventing pinned-version semantics no client
  # sends; the segment is accepted and ignored on purpose, not by oversight.
  post "/store/addons/:slug/update/:version" do
    handle_update(conn, slug)
  end

  # Legacy alias, same as the install routes above.
  post "/addons/:slug/update" do
    handle_update(conn, slug)
  end

  post "/addons/:slug/start" do
    lifecycle_action(conn, slug, &App.start/1)
  end

  post "/addons/:slug/stop" do
    lifecycle_action(conn, slug, &App.stop/1)
  end

  post "/addons/:slug/restart" do
    lifecycle_action(conn, slug, &App.restart/1)
  end

  # `{"remove_config": bool}` is accepted (Core's `AddonsOptions`/uninstall
  # payload) and ignored — this emulator has no separate "keep config"
  # retention to honor; an uninstall always purges the data dir.
  post "/addons/:slug/uninstall" do
    lifecycle_action(conn, slug, &App.uninstall/1)
  end

  # `POST /addons/{slug}/options` (SCHEMA_OPTIONS). Implements three keys:
  # `options` (`null` resets to no user options, a map is validated against
  # the add-on's schema — merged over its config defaults, mirroring what
  # the app's start would write — and, only if valid, stored raw via
  # `App.set/2`), `watchdog`, and `ingress_panel` (both booleans,
  # persisted via `App.set/2` — §B3.1/§B8 of
  # `docs/contract-2026.7-m4b-ingress-watchdog.md`; the real Supervisor sets
  # both from this same handler, sharing `SCHEMA_OPTIONS`). Other
  # SCHEMA_OPTIONS keys (`boot`, `auto_update`, …) aren't modeled yet;
  # they're accepted and ignored rather than 400ing a caller that also sets
  # them. Never restarts the add-on itself — the caller is expected to
  # follow up with `.../restart` if it wants the new options live.
  post "/addons/:slug/options" do
    handle_addon_options(conn, slug)
  end

  # `POST /addons/{slug}/security` (SCHEMA_SECURITY) — the protection-mode
  # setter. `{"protected": bool}`; the key is optional upstream, so a body
  # without it is a 200 no-op rather than a 400.
  post "/addons/:slug/security" do
    handle_addon_security(conn, slug)
  end

  # The frontend's config page calls this **before** every save and aborts on
  # anything other than `valid: true`, so without it the Save button fails
  # for every add-on — `supervisor-app-config.ts::_saveTapped` awaits
  # `validateHassioAddonOption` and throws its message before it ever POSTs
  # the options.
  #
  # Upstream shape (`api/apps.py::options_validate`): the body is the options
  # map **itself**, not `{"options": …}`, and an empty body falls back to the
  # add-on's stored options. Always HTTP 200 — invalid options are a `valid:
  # false` payload, not an error status. `pwned` is always `false` here:
  # upstream's have-i-been-pwned lookup needs an outbound API Vagus doesn't
  # make, and reporting `null` (its "check failed" value) would make Core
  # refuse the save whenever `sys_security.force` is on.
  post "/addons/:slug/options/validate" do
    handle_addon_options_validate(conn, slug)
  end

  # Every app here runs a prebuilt image and none has a stdin pipe, so both
  # are refusals for any installed app, worded as upstream's
  # `AppRebuildImageBasedError` and `AppNotSupportedWriteStdinError`.
  post "/addons/:slug/rebuild" do
    refuse_unsupported(conn, slug, &"Cannot rebuild app #{&1.name}, it is image-based")
  end

  post "/addons/:slug/stdin" do
    refuse_unsupported(conn, slug, &"App #{&1.slug} does not support writing to stdin")
  end

  # -- Stats coordinator (60s) -----------------------------------------------

  get "/core/stats" do
    Envelope.send_ok(conn, CoreStats.build!(container_stats(core_container())))
  end

  get "/supervisor/stats" do
    Envelope.send_ok(conn, CoreStats.build!(container_stats(supervisor_container())))
  end

  # Real per-add-on resource usage from the engine (§A5/P5-T2). Readable by the
  # supervisor (Core) for any slug and by an add-on for itself.
  get "/addons/:slug/stats" do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} ->
        Envelope.send_ok(conn, CoreStats.build!(container_stats("addon_#{resolved}")))

      {:error, :forbidden} ->
        refuse(conn, :not_this_app)
    end
  end

  # -- Logs (§A5) — text/plain, one entry per line, X-First-Cursor +
  # X-Accel-Buffering headers. One-shot routes here; live `/follow`
  # streaming in the section below. Sourced from the engine's container
  # logs; families without a container (host) are honestly empty. ------------

  get "/addons/:slug/logs" do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} -> send_logs(conn, "addon_#{resolved}")
      {:error, :forbidden} -> refuse(conn, :not_this_app)
    end
  end

  get "/addons/:slug/logs/latest" do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} -> send_logs(conn, "addon_#{resolved}", no_colors: true)
      {:error, :forbidden} -> refuse(conn, :not_this_app)
    end
  end

  get("/core/logs", do: send_logs(conn, core_container()))
  get("/core/logs/latest", do: send_logs(conn, core_container(), no_colors: true))
  get("/supervisor/logs", do: send_logs(conn, supervisor_container()))
  get("/supervisor/logs/latest", do: send_logs(conn, supervisor_container(), no_colors: true))
  get("/host/logs", do: send_logs(conn, nil))
  get("/host/logs/latest", do: send_logs(conn, nil, no_colors: true))

  # -- Logs: live `/follow` streaming (§A5) — chunked text/plain, connection
  # held open. Container families ride a per-connection engine follow
  # (`Vagus.Runtime.Engine.follow_logs/3`; its tail=N carries the backfill on
  # the SAME stream, so no separate backfill write — no gap, no duplication). The native broker
  # subscribes to its Native.Logs buffer. Sourceless families stream an
  # honest empty body and close. ---------------------------------------------

  get "/addons/:slug/logs/follow" do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} -> follow_logs(conn, "addon_#{resolved}")
      {:error, :forbidden} -> refuse(conn, :not_this_app)
    end
  end

  get("/core/logs/follow", do: follow_logs(conn, core_container()))
  get("/supervisor/logs/follow", do: follow_logs(conn, supervisor_container()))
  get("/host/logs/follow", do: follow_logs(conn, nil))

  # /homeassistant/* is the contract's alias of /core/* (§A5).
  get("/homeassistant/logs", do: send_logs(conn, core_container()))
  get("/homeassistant/logs/latest", do: send_logs(conn, core_container(), no_colors: true))
  get("/homeassistant/logs/follow", do: follow_logs(conn, core_container()))

  # audio/dns/multicast: Vagus runs no dedicated plugin containers for these
  # families — every route streams/serves an honest empty body (§A5: a log
  # poll must not error).
  get("/audio/logs", do: send_logs(conn, nil))
  get("/audio/logs/latest", do: send_logs(conn, nil, no_colors: true))
  get("/audio/logs/follow", do: follow_logs(conn, nil))
  get("/dns/logs", do: send_logs(conn, nil))
  get("/dns/logs/latest", do: send_logs(conn, nil, no_colors: true))
  get("/dns/logs/follow", do: follow_logs(conn, nil))
  get("/multicast/logs", do: send_logs(conn, nil))
  get("/multicast/logs/latest", do: send_logs(conn, nil, no_colors: true))
  get("/multicast/logs/follow", do: follow_logs(conn, nil))

  # Boots (§A5): no journald on Nerves, so this device has exactly one boot —
  # bootid `0` (or our literal boot id) serves the current source, any other
  # offset/id is honestly empty. `/host/logs/boots` below reports the single
  # boot consistently.
  get("/host/logs/boots/:bootid", do: send_logs(conn, nil))
  get("/host/logs/boots/:bootid/follow", do: follow_logs(conn, nil))
  get("/core/logs/boots/:bootid", do: send_logs(conn, boot_ref(bootid, core_container())))

  get "/core/logs/boots/:bootid/follow" do
    follow_logs(conn, boot_ref(bootid, core_container()))
  end

  get "/homeassistant/logs/boots/:bootid" do
    send_logs(conn, boot_ref(bootid, core_container()))
  end

  get "/homeassistant/logs/boots/:bootid/follow" do
    follow_logs(conn, boot_ref(bootid, core_container()))
  end

  get "/supervisor/logs/boots/:bootid" do
    send_logs(conn, boot_ref(bootid, supervisor_container()))
  end

  get "/supervisor/logs/boots/:bootid/follow" do
    follow_logs(conn, boot_ref(bootid, supervisor_container()))
  end

  get "/addons/:slug/logs/boots/:bootid" do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} -> send_logs(conn, boot_ref(bootid, "addon_#{resolved}"))
      {:error, :forbidden} -> refuse(conn, :not_this_app)
    end
  end

  get "/addons/:slug/logs/boots/:bootid/follow" do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} -> follow_logs(conn, boot_ref(bootid, "addon_#{resolved}"))
      {:error, :forbidden} -> refuse(conn, :not_this_app)
    end
  end

  get("/audio/logs/boots/:bootid", do: send_logs(conn, nil))
  get("/audio/logs/boots/:bootid/follow", do: follow_logs(conn, nil))
  get("/dns/logs/boots/:bootid", do: send_logs(conn, nil))
  get("/dns/logs/boots/:bootid/follow", do: follow_logs(conn, nil))
  get("/multicast/logs/boots/:bootid", do: send_logs(conn, nil))
  get("/multicast/logs/boots/:bootid/follow", do: follow_logs(conn, nil))

  # JSON side-endpoints (§A5): one boot (we don't track journald boots), no
  # extra syslog identifiers.
  get "/host/logs/boots" do
    Envelope.send_ok(conn, %{boots: %{"0" => "vagus"}})
  end

  get "/host/logs/identifiers" do
    Envelope.send_ok(conn, %{identifiers: []})
  end

  # Not called by the hassio integration's coordinator in this Core
  # version, but still a real route (e.g. the frontend's supervisor/api WS
  # passthrough) — implemented as a valid, idle response (§8, §21).
  get "/available_updates" do
    Envelope.send_ok(conn, AvailableUpdates.build!(StaticData.available_updates()))
  end

  # Polled by hassio's addon_panel setup at every Core boot (observed on
  # device 2026-07-20: 404 here logs "Can't read panel info: not found").
  # Raw-dict path in Core (no aiohasupervisor model) — `data["panels"]` is a
  # map of addon-slug → panel config. Backed by `Vagus.Ingress.Panels.list/0`
  # (IW-P2-T3; §B4.1) — one entry per installed ingress-capable add-on,
  # `enable` reflecting its `ingress_panel` toggle. §B1.4 explicitly does NOT
  # put this route in the ingress-proxy's no-security-check bypass — that
  # covers only the per-request proxy path `/ingress/{token}/.*` — so it goes
  # through normal token validation like every other route.
  #
  # It then needs `ROLE_ADMIN`, not merely a valid token (audit A5): upstream
  # lists no `/ingress/…` alternative in any role below admin
  # (`security.py` L129-158), so this falls through to `role_access[admin]`.
  # `Vagus.API.Tiers`' catch-all is that fallthrough, which is why there is no
  # entry for the route in its table and no guard here. The body carries no
  # secrets — `Vagus.Ingress.Panels.list/0` emits title/icon/admin/enable only
  # — but serving every installed add-on an inventory of the others is still a
  # disclosure upstream does not make.
  get "/ingress/panels" do
    Envelope.send_ok(conn, %{panels: Vagus.Ingress.Panels.list()})
  end

  # -- Ingress session lifecycle (IW-P2-T1; §B1.1/B1.2) ----------------------
  # Both routes are `@require_home_assistant` upstream: only a caller
  # authenticated as Core's own Supervisor token may create/renew a session
  # — resolved to `:supervisor` by `Vagus.API.Auth`, same as `home_assistant?`
  # elsewhere in this router. Deliberately **401**, not this router's usual
  # 403-for-wrong-caller pattern (e.g. `supervisor_only/2`'s backup routes) —
  # upstream's `@require_home_assistant` wrapper raises `HTTPUnauthorized`
  # specifically, and the contract calls this out as the one place a
  # wrong-caller rejection isn't a 403. `Vagus.API.Tiers`' two
  # `["ingress", …]` rows (`caller: :supervisor`) give that 401 first.
  post "/ingress/session" do
    if conn.assigns.caller == :supervisor do
      # Core sends the requesting user's id under the wire key `user_id`
      # (`ATTR_SESSION_DATA_USER_ID`, `homeassistant/components/hassio/const.py`)
      # — `session_data_user_id` is upstream's *constant name*, not the key,
      # and is accepted here only as a compatibility alias. Recorded on the
      # session (`Vagus.Ingress.session_user/2`) because it is the only
      # identity a later proxied ingress request carries; the body is
      # optional, and a request without it still gets a session (no 400).
      user_id = conn.body_params["user_id"] || conn.body_params["session_data_user_id"]
      {:ok, token} = Vagus.Ingress.create_session(Vagus.Ingress, user_id: user_id)
      Envelope.send_ok(conn, %{session: token})
    else
      refuse(conn, :not_core)
    end
  end

  post "/ingress/validate_session" do
    if conn.assigns.caller == :supervisor do
      case Map.fetch(conn.body_params, "session") do
        {:ok, session} when is_binary(session) ->
          case Vagus.Ingress.validate_session(session) do
            :ok -> Envelope.send_ok(conn, %{})
            :error -> Envelope.send_error(conn, "Session does not exist", 401)
          end

        _missing_or_invalid ->
          Envelope.send_error(conn, "session is required", 400)
      end
    else
      refuse(conn, :not_core)
    end
  end

  # -- Discovery registry (§A3.2) --------------------------------------------
  # An add-on publishes a discovery message (POST) for a service it declares
  # in its config.yaml `discovery:` list; Supervisor mints a uuid, stores it,
  # and pushes the message (minus `config`) to Core, which re-fetches the full
  # record here and drives a config flow. Core reads the list at every boot
  # (`@require_home_assistant` → the supervisor token); add-ons only write.
  #
  # Both reads are `@require_home_assistant` upstream, and that wrapper raises
  # `HTTPUnauthorized` — **401**, not this router's usual 403-for-wrong-caller
  # shape — same as the `/ingress/session`/`/ingress/validate_session` pair
  # above (`supervisor/api/utils.py::require_home_assistant`). Audit E3/H3:
  # these two were left at 403, the router's default for "wrong caller",
  # because they were written before the ingress-session precedent existed.
  # `POST /discovery` and `DELETE /discovery/:uuid` are a different upstream
  # decorator (`APIForbidden`, genuinely 403) and must NOT be changed to match.
  #
  # `Vagus.API.Tiers` enforces only the bypass tier here and marks both rows
  # `handler:`: a read and a write share each path, and the write's grant is
  # in the body or the stored message. Who may read, provide or delete is
  # decided by these four guards alone.

  get "/discovery" do
    if home_assistant?(conn.assigns.caller) do
      messages = App.discoveries()

      services =
        messages
        |> Enum.group_by(& &1.service, & &1.addon)
        |> Map.new(fn {service, slugs} -> {service, Enum.uniq(slugs)} end)

      Envelope.send_ok(conn, %{
        discovery: Enum.map(messages, &discovery_view/1),
        services: services
      })
    else
      Envelope.send_error(conn, "unauthorized", 401)
    end
  end

  get "/discovery/:uuid" do
    if home_assistant?(conn.assigns.caller) do
      case App.discovery(uuid) do
        {:ok, message} -> Envelope.send_ok(conn, discovery_view(message))
        :error -> Envelope.send_error(conn, "Discovery message not found", 404)
      end
    else
      Envelope.send_error(conn, "unauthorized", 401)
    end
  end

  post "/discovery" do
    with {:addon, %{slug: slug, discovery: declared}} <- conn.assigns.caller,
         {:ok, service, config} <- validate_discovery(conn.body_params),
         true <- service in declared do
      case App.add_discovery(slug, service, config) do
        {:ok, message, _outcome} ->
          Envelope.send_ok(conn, %{uuid: message.uuid})

        {:error, :unavailable} ->
          Envelope.send_error(conn, "App #{slug} is not available", 503)
      end
    else
      {:error, message} -> Envelope.send_error(conn, message, 400)
      # A non-add-on caller, or an add-on that didn't declare the service.
      _ -> Envelope.send_error(conn, "Caller may not provide this discovery", 403)
    end
  end

  delete "/discovery/:uuid" do
    case conn.assigns.caller do
      {:addon, %{slug: slug}} ->
        case App.delete_discovery(slug, uuid) do
          {:ok, _message} ->
            Envelope.send_ok(conn, %{})

          {:error, :not_found} ->
            Envelope.send_error(conn, "Discovery message not found", 404)

          {:error, :not_owner} ->
            Envelope.send_error(conn, "Caller does not own this discovery", 403)
        end

      _ ->
        Envelope.send_error(conn, "Caller may not delete discovery", 403)
    end
  end

  # Polled by Core's backup integration ("hassio.local" agent — observed on
  # device 2026-07-20: 404 logs "Unexpected error for hassio.local: not
  # found"). aiohasupervisor `BackupList` requires only `backups`;
  # `GET /backups/info` (`BackupsInfo`) additionally requires
  # `days_until_stale` (Supervisor default: 30). Backed by `Vagus.Backups`
  # (M4-P6-T2; §A4).
  #
  # Auth is `Vagus.API.Tiers`' `:backup` requirement for the whole family —
  # upstream's `ROLE_BACKUP` (`security.py` L123-128, `/backups.*`), which
  # `ROLE_MANAGER`/`ROLE_ADMIN` and Core also satisfy. These routes were
  # `supervisor_only/2` until the 2026-07-29 audit (finding A4): a backup
  # add-on declaring `hassio_role: backup` exists precisely to drive them, and
  # refusing it broke assumed behaviour. The two `/…/info` reads grade one
  # step lower still (`role_access[default]`'s `/.+/info`), exactly as
  # upstream does.

  get "/backups" do
    entries = Backups.list() |> Enum.map(&backup_list_entry/1)
    Envelope.send_ok(conn, %{backups: entries})
  end

  get "/backups/info" do
    entries = Backups.list() |> Enum.map(&backup_list_entry/1)
    Envelope.send_ok(conn, %{backups: entries, days_until_stale: 30})
  end

  get "/backups/:slug/info" do
    case Backups.get(slug) do
      {:ok, entry} -> Envelope.send_ok(conn, backup_info(entry))
      :error -> Envelope.send_error(conn, "Backup does not exist", 404)
    end
  end

  post "/backups/new/partial" do
    handle_backup_new_partial(conn, conn.body_params)
  end

  post "/backups/new/upload" do
    handle_backup_upload(conn)
  end

  post "/backups/:slug/restore/partial" do
    handle_backup_restore(conn, slug, conn.body_params)
  end

  get "/backups/:slug/download" do
    handle_backup_download(conn, slug)
  end

  delete "/backups/:slug" do
    case Backups.delete(slug) do
      :ok -> Envelope.send_ok(conn, %{})
      :error -> Envelope.send_error(conn, "Backup does not exist", 404)
    end
  end

  post "/backups/reload" do
    :ok = Backups.reload()
    Envelope.send_ok(conn, %{})
  end

  # -- Add-on service registry (§A3.1) ---------------------------------------
  # An add-on that provides a service (e.g. Mosquitto → mqtt) publishes its
  # connection config; Core/other add-ons read it. Access is by the caller's
  # `services_role` grant (from its config.yaml `services:`).
  #
  # `Vagus.API.Tiers`' `["services", :_]` row refuses an app with no role for
  # the service first. Provide against read, and Core's read-only access, are
  # decided only here.

  get "/services" do
    Envelope.send_ok(conn, %{services: Policy.services_view(App.services())})
  end

  post "/services/:service" do
    if Policy.may_provide?(conn.assigns.caller, service) do
      case validate_service(service, conn.body_params) do
        {:ok, data} ->
          slug = addon_slug(conn.assigns.caller)

          case App.provide_service(slug, service, data) do
            :ok ->
              Envelope.send_ok(conn, %{})

            {:error, :already_provided} ->
              Envelope.send_error(conn, "Service already provided", 400)

            {:error, :unavailable} ->
              Envelope.send_error(conn, "App #{slug} is not available", 503)
          end

        {:error, message} ->
          Envelope.send_error(conn, message, 400)
      end
    else
      refuse(conn, :service, service)
    end
  end

  get "/services/:service" do
    if Policy.may_read_service?(conn.assigns.caller, service) do
      case App.service(service) do
        # The provider under the legacy `addon` key, the shape Core's
        # `aiohasupervisor` reads.
        {:ok, slug, data} -> Envelope.send_ok(conn, Map.put(data, "addon", slug))
        :error -> Envelope.send_error(conn, "Service not enabled", 400)
      end
    else
      refuse(conn, :service, service)
    end
  end

  delete "/services/:service" do
    # Not provided, or provided by another app: upstream answers ok either way.
    if Policy.may_provide?(conn.assigns.caller, service) do
      _ = App.withdraw_service(addon_slug(conn.assigns.caller), service)
      Envelope.send_ok(conn, %{})
    else
      refuse(conn, :service, service)
    end
  end

  # -- Add-on auth API (§A3.3) -----------------------------------------------
  # A provider add-on with `auth_api: true` (e.g. Mosquitto's NGINX) validates
  # an external client's HA username/password. Credentials arrive as Basic
  # header, JSON, or form body (in that order); the add-on itself authenticates
  # via `X-Supervisor-Token` (so the `Authorization` header is free for Basic).
  # Success → 200; failure → 401 + `WWW-Authenticate`.
  # `Vagus.API.Tiers`' `["auth"]` row (`requires: :auth_api`) refuses first.

  get "/auth" do
    handle_auth(conn)
  end

  post "/auth" do
    handle_auth(conn)
  end

  # Unlike `GET|POST /auth`, this is NOT an `auth_api` grant route. Upstream
  # puts `/auth/cache` in `role_access[manager]` (`security.py` L135) and its
  # handler (`api/auth.py::cache`) makes no `access_auth_api` check at all —
  # so Core's own token works and a `hassio_role: default` add-on's does not,
  # whatever its `auth_api` flag says. Vagus had it exactly inverted (audit
  # A6/B2): an `auth_api: true` default-role add-on was admitted and Core was
  # refused with 403, so any Core-side flow clearing the Supervisor auth cache
  # failed. `Vagus.API.Tiers` now carries the whole check — `:manager` — and
  # there is nothing left for the handler to decide.
  delete "/auth/cache" do
    :ok = Vagus.Auth.reset_cache()
    Envelope.send_ok(conn, %{})
  end

  # -- Entry setup (once) ----------------------------------------------------

  get "/supervisor/ping" do
    Envelope.send_ok(conn, %{})
  end

  # Wire path is "core/options", NOT "homeassistant/options" (§5) — fired
  # at every entry setup with {ssl, port, refresh_token}, most importantly
  # the Supervisor-user refresh token (§5) EventPusher/Client need. "/homeassistant/options"
  # is also registered (P3-T1) in case a client posts to the aiohasupervisor
  # attribute-name path instead — Core 2026.7.2 itself always posts to
  # "core/options", but both routes persist identically via
  # Vagus.Core.TokenStore. Accepted fields are whitelisted against contract
  # §22 (Vagus.Core.TokenStore.accepted_fields/0); anything else is ignored.
  # Always an ok envelope, whether or not refresh_token is present (an
  # options-only call, e.g. ssl/port with no token change, is valid).
  post "/core/options" do
    handle_core_options(conn)
  end

  post "/homeassistant/options" do
    handle_core_options(conn)
  end

  # -- Core lifecycle (CL-P3-T1) ----------------------------------------------
  #
  # Every route here is supervisor-only (Core drives start/stop/restart/
  # rebuild/check/update from the frontend's Core dashboard; an add-on never
  # manages Core's lifecycle) — a non-supervisor caller gets a 403 before any
  # `Lifecycle`/`ConfigCheck` call, via `supervisor_only/2` (same guard as the
  # `/backups...` routes).
  #
  # Every lifecycle op funnels through `Vagus.Core.Lifecycle`'s single
  # non-blocking `:global.trans` mutex (see that module's moduledoc
  # "Serialization" section) — there is exactly one Core container, so a
  # second lifecycle call arriving while one is already in flight gets
  # `{:error, :busy}` back immediately rather than queueing;
  # `send_core_lifecycle_error/2` maps that to 409 below. `:core_lifecycle`/
  # `:core_config_check` are per-request config seams (default
  # `Vagus.Core.Lifecycle`/`Vagus.Core.ConfigCheck`), resolved the same way
  # `core_container/0` resolves its config value — tests inject a stub module
  # via `Application.put_env/3` instead of a real engine/HTTP probe.
  # `/homeassistant/*` are the contract's alias of `/core/*` (same convention
  # as the logs routes above).
  #
  # `restart`/`rebuild` read the body for `safe_mode`/`force` (audit E3) —
  # `handle_core_restart_or_rebuild/2` validates it before either `Lifecycle`
  # function runs, mirroring `validate_core_update_version/1`'s "malformed
  # input must never reach the lock/pull machinery" stance below. `start`/
  # `stop` take no body, matching upstream (neither route's schema there
  # accepts anything).
  #
  # `POST /core/update` can run for minutes — pulling a multi-GB Core image
  # on a slow device, then the health gate. Wrapped in a
  # `home_assistant_core_update` job (see `run_core_update/2`):
  # `background: true` returns `{job_id}` immediately. The sync path holds the
  # request until `Lifecycle.update/2` returns. Bandit's `read_timeout` does
  # not end that: it times reads from the client, not a handler. What does is
  # in `Lifecycle`: the pull has a deadline, the health gate has
  # `Vagus.Core.Health`'s, and any other engine call fails once the engine
  # is silent for the adapter's receive timeout. `backup: true` is
  # refused (audit E4) rather than silently ignored — see
  # `validate_core_update_backup/1`.

  post "/core/start" do
    core_lifecycle_action(conn, fn -> core_lifecycle().start() end)
  end

  post "/core/stop" do
    core_lifecycle_action(conn, fn -> core_lifecycle().stop() end)
  end

  post "/core/restart" do
    handle_core_restart_or_rebuild(conn, fn opts -> core_lifecycle().restart(opts) end)
  end

  post "/core/rebuild" do
    handle_core_restart_or_rebuild(conn, fn opts -> core_lifecycle().rebuild(opts) end)
  end

  post "/core/check" do
    core_check_action(conn)
  end

  post "/core/update" do
    core_update_action(conn)
  end

  post "/homeassistant/start" do
    core_lifecycle_action(conn, fn -> core_lifecycle().start() end)
  end

  post "/homeassistant/stop" do
    core_lifecycle_action(conn, fn -> core_lifecycle().stop() end)
  end

  post "/homeassistant/restart" do
    handle_core_restart_or_rebuild(conn, fn opts -> core_lifecycle().restart(opts) end)
  end

  post "/homeassistant/rebuild" do
    handle_core_restart_or_rebuild(conn, fn opts -> core_lifecycle().rebuild(opts) end)
  end

  post "/homeassistant/check" do
    core_check_action(conn)
  end

  post "/homeassistant/update" do
    core_update_action(conn)
  end

  # Validated against upstream's declared vocabulary (PREVENT_EXTRA schema —
  # an unknown key 400s, same C5/`reject_unknown_keys/2` pattern as the
  # backup routes). `timezone`/`country`/`diagnostics` are persisted to
  # `Vagus.API.SupervisorOptions` and read back by `GET supervisor/info`/
  # `GET info` (audit E5); the rest (`channel`, `addons_repositories`,
  # `wait_boot`, `debug`, `debug_block`, `logging`, `auto_update`,
  # `detect_blocking_io`) are type/enum-checked then dropped — Vagus has no
  # channel/debug/wait_boot machinery to apply them to, same
  # "validate shape, then ignore" standing rule
  # `Vagus.Backend.Network.WireConfig`'s moduledoc documents for its own
  # unsupported fields.
  post "/supervisor/options" do
    case validate_supervisor_options(conn.body_params) do
      {:ok, persisted} ->
        case SupervisorOptions.put(persisted) do
          :ok ->
            Envelope.send_ok(conn, %{})

          {:error, {:not_durable, _reason}} ->
            Envelope.send_error(
              conn,
              "the options were applied but may not survive a power loss",
              500
            )

          {:error, _reason} ->
            Envelope.send_error(conn, "the options could not be saved", 500)
        end

      {:error, message} ->
        Envelope.send_error(conn, message, 400)
    end
  end

  # -- Honest no-ops (accepted, do nothing) -----------------------------------

  # These three (audit G4) previously left `Vagus.Core.Versions`' 24h
  # `latest` cache untouched — the frontend's "Check for updates" button
  # calls `reload_updates` before every non-scheduled refresh, so on Vagus
  # it "succeeded" while the version stayed stale for up to a day.
  # `invalidate/1` expires the cache so the next read refetches; the
  # response itself stays the same honest no-op envelope upstream returns.
  # `Vagus.OS.Updater.check_now/1` (fire-and-forget cast; a no-op :ok on
  # :host where the updater is disabled) refreshes the OS feed the same
  # way, so the button also updates the OS entity's version_latest.
  post "/supervisor/reload" do
    Versions.invalidate(core_versions_server())
    Vagus.OS.Updater.check_now()
    Envelope.send_ok(conn, %{})
  end

  post "/refresh_updates" do
    Versions.invalidate(core_versions_server())
    Vagus.OS.Updater.check_now()
    Envelope.send_ok(conn, %{})
  end

  post "/reload_updates" do
    Versions.invalidate(core_versions_server())
    Vagus.OS.Updater.check_now()
    Envelope.send_ok(conn, %{})
  end

  # Fired by the addon coordinator on non-scheduled refreshes, before
  # re-listing addons (§3). Re-fetches the store repositories.
  post "/store/reload" do
    # Per-repository fetch failures don't fail the call: upstream's
    # `StoreManager.reload` reports a repository that didn't come down as
    # "not updated", not as an error, and the surviving catalog is still
    # served. They are logged, and the boot refresher retries on them.
    {:ok, _count, _errors} = Store.reload()
    Envelope.send_ok(conn, %{})
  end

  # -- Honest errors: genuinely not supported by this emulator yet -----------

  post "/supervisor/restart" do
    Envelope.send_error(conn, "supervisor/restart is not supported yet", 400)
  end

  post "/supervisor/update" do
    Envelope.send_error(conn, "supervisor/update is not supported yet", 400)
  end

  match _ do
    refuse(conn, :not_found)
  end

  defp handle_core_options(conn) do
    :ok = TokenStore.put_options(conn.body_params)
    Envelope.send_ok(conn, %{})
  end

  # -- Supervisor options (audit E5) ------------------------------------------

  # Upstream's `SCHEMA_OPTIONS` (`supervisor/api/supervisor.py`), PREVENT_EXTRA.
  @supervisor_options_keys ~w(
    channel addons_repositories timezone country wait_boot debug debug_block
    logging diagnostics auto_update detect_blocking_io feature_flags
  )
  @supervisor_options_channels ~w(stable beta dev)
  @supervisor_options_logging_levels ~w(debug info warning error critical)

  # Validates every declared key's shape (types/enums), including the ones
  # this emulator can't act on, then returns only the subset
  # `Vagus.API.SupervisorOptions` persists. See the moduledoc note on the
  # route above for why the rest are validated-then-dropped rather than
  # rejected outright.
  defp validate_supervisor_options(params) do
    with :ok <- reject_unknown_keys(params, @supervisor_options_keys),
         {:ok, _channel} <-
           fetch_typed(params, "channel", &validate_enum(&1, @supervisor_options_channels)),
         {:ok, _repos} <- fetch_typed(params, "addons_repositories", &validate_string_list/1),
         {:ok, timezone} <- fetch_typed(params, "timezone", &validate_timezone/1),
         {:ok, country} <- fetch_typed(params, "country", &validate_short_string/1),
         {:ok, _wait_boot} <- fetch_typed(params, "wait_boot", &validate_integer/1),
         {:ok, _debug} <- fetch_typed(params, "debug", &validate_boolean/1),
         {:ok, _debug_block} <- fetch_typed(params, "debug_block", &validate_boolean/1),
         {:ok, _logging} <-
           fetch_typed(params, "logging", &validate_enum(&1, @supervisor_options_logging_levels)),
         {:ok, diagnostics} <- fetch_typed(params, "diagnostics", &validate_boolean/1),
         {:ok, _auto_update} <- fetch_typed(params, "auto_update", &validate_boolean/1),
         {:ok, _detect_blocking_io} <-
           fetch_typed(params, "detect_blocking_io", &validate_boolean/1),
         {:ok, feature_flags} <- fetch_typed(params, "feature_flags", &validate_feature_flags/1) do
      persisted =
        %{}
        |> put_if_present("timezone", timezone)
        |> put_if_present("country", country)
        |> put_if_present("diagnostics", diagnostics)
        |> put_if_present("feature_flags", feature_flags)

      {:ok, persisted}
    end
  end

  # Upstream's `{vol.Coerce(FeatureFlag): vol.Boolean()}`: every key a known
  # flag, every value a boolean. `Vagus.API.SupervisorOptions` keeps the app
  # flags and drops the V2 ones, which have nothing here to switch.
  defp validate_feature_flags(%{} = flags) do
    names = SupervisorOptions.feature_flag_names()

    cond do
      unknown = Enum.find(Map.keys(flags), &(&1 not in names)) ->
        {:error, "has unknown flag #{inspect(unknown, limit: 20, printable_limit: 64)}"}

      not Enum.all?(Map.values(flags), &is_boolean/1) ->
        {:error, "values must be booleans"}

      true ->
        {:ok, flags}
    end
  end

  defp validate_feature_flags(_other), do: {:error, "must be an object"}

  # Runs `validator` against `params[key]` when present, prefixing any error
  # with the field name (so a 400 body reads e.g. "timezone must be a
  # string" instead of just "must be a string"). Absent -> `{:ok, nil}`,
  # never validated — every field here is optional.
  defp fetch_typed(params, key, validator) do
    case Map.fetch(params, key) do
      :error -> {:ok, nil}
      {:ok, value} -> validator.(value) |> prefix_type_error(key)
    end
  end

  defp prefix_type_error({:ok, _} = ok, _key), do: ok
  defp prefix_type_error({:error, msg}, key), do: {:error, "#{key} #{msg}"}

  # `timezone` is served back to every `:default`-tier caller via
  # `GET /supervisor/info`/`GET /info` and survives reboot
  # (`Vagus.API.SupervisorOptions` persists it), so unlike a plain
  # "must be a string" check, this one needed a bound (security-phase6.md
  # W1). IANA tz names are short ASCII (e.g. "America/Los_Angeles");
  # upstream validates the value against a real tz database
  # (`voluptuous`'s zoneinfo check). Vagus has no tz database to check
  # against, so this is the honest subset: printable, no control
  # characters, ≤64 bytes — shape, not membership. `String.printable?/1`
  # is not used for the control-character check: this Unicode data set
  # treats several C0 codes (BEL, TAB, LF, CR, and notably ESC — the
  # ANSI-escape lead byte) as "printable", so the check below is explicit
  # rather than delegated to it.
  @control_char_re ~r/[\x00-\x1F\x7F]/
  defp validate_timezone(v) when is_binary(v) and byte_size(v) in 1..64 do
    if Regex.match?(@control_char_re, v) do
      {:error, "must not contain control characters"}
    else
      {:ok, v}
    end
  end

  defp validate_timezone(_other),
    do: {:error, "must be a string of 1-64 bytes with no control characters"}

  # "Short" (audit's wording): not a real ISO-3166 check, just shape —
  # upstream's own `country` schema is similarly loose (`vol.All(str,
  # vol.Length(min=1))`, no allowlist). Control chars rejected for the
  # same reason as timezone above: a 9-byte ANSI escape fits inside the
  # 10-byte bound, and the value is served back to every default-tier
  # caller.
  defp validate_short_string(v) when is_binary(v) and byte_size(v) in 1..10 do
    if Regex.match?(@control_char_re, v) do
      {:error, "must not contain control characters"}
    else
      {:ok, v}
    end
  end

  defp validate_short_string(_other), do: {:error, "must be a short (1-10 byte) string"}

  defp validate_boolean(v) when is_boolean(v), do: {:ok, v}
  defp validate_boolean(_other), do: {:error, "must be a boolean"}

  defp validate_integer(v) when is_integer(v), do: {:ok, v}
  defp validate_integer(_other), do: {:error, "must be an integer"}

  defp validate_enum(v, allowed) when is_binary(v) do
    if v in allowed do
      {:ok, v}
    else
      {:error, "must be one of #{Enum.join(allowed, ", ")}"}
    end
  end

  defp validate_enum(_other, allowed),
    do: {:error, "must be one of #{Enum.join(allowed, ", ")}"}

  defp validate_string_list(v) when is_list(v) do
    if Enum.all?(v, &is_binary/1) do
      {:ok, v}
    else
      {:error, "must be a list of strings"}
    end
  end

  defp validate_string_list(_other), do: {:error, "must be a list of strings"}

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)

  # Overlays `overrides` onto `attrs`, skipping any `nil` value — used by
  # `GET info`/`GET supervisor/info` so an unposted `Vagus.API.SupervisorOptions`
  # field falls through to `StaticData`'s default instead of clobbering it
  # with an explicit `nil`.
  defp merge_present(attrs, overrides) do
    present = overrides |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()
    Map.merge(attrs, present)
  end

  # G5: `/info`'s `homeassistant` must read the same fact `/core/info`'s
  # `version` does (`Vagus.Core.Versions.installed/1`) rather than a
  # separate compile-time constant, or the two can disagree mid-poll.
  # Tolerant of a `Versions.installed/1` exit — `/info` is the hassio
  # coordinator's main poll and must never 500 the whole thing over a
  # `Vagus.Core.Versions` hiccup (G2 raised its call timeout well above the
  # fetch's own, but this is extra insurance for that specific endpoint).
  defp live_homeassistant_version(static_fallback) do
    case safe_versions_installed() do
      {:ok, version} -> version
      :error -> static_fallback
    end
  end

  defp safe_versions_installed do
    {:ok, Versions.installed(core_versions_server())}
  catch
    :exit, reason ->
      Logger.warning(
        "Vagus.API.Router: GET /info Versions.installed/1 exited (#{inspect(reason)}) " <>
          "— falling back to the static Core version"
      )

      :error
  end

  # -- Core lifecycle helpers (CL-P3-T1) --------------------------------------

  # `start`/`stop` share this shape: no request body, `:ok` -> ok envelope,
  # `{:error, reason}` -> mapped status below.
  defp core_lifecycle_action(conn, fun) do
    supervisor_only(conn, fn ->
      case fun.() do
        :ok -> Envelope.send_ok(conn, %{})
        {:error, reason} -> send_core_lifecycle_error(conn, reason)
      end
    end)
  end

  # `restart`/`rebuild`'s body-reading sibling of `core_lifecycle_action/2`
  # (audit E3) — `fun` is `Lifecycle.restart/1` or `Lifecycle.rebuild/1`.
  # Body validated BEFORE either function runs, same "malformed input never
  # reaches the lock" stance `core_update_action/1` already takes for
  # `version`.
  defp handle_core_restart_or_rebuild(conn, fun) do
    supervisor_only(conn, fn ->
      case validate_core_lifecycle_body(conn.body_params) do
        {:ok, opts} ->
          case fun.(opts) do
            :ok -> Envelope.send_ok(conn, %{})
            {:error, reason} -> send_core_lifecycle_error(conn, reason)
          end

        {:error, message} ->
          Envelope.send_error(conn, message, 400)
      end
    end)
  end

  # Upstream's restart/rebuild schema, PREVENT_EXTRA:
  # `{safe_mode: bool = false, force: bool = false}`. `force` is
  # type-checked but never threaded into `opts` — `Lifecycle` has no gate
  # for it to bypass (see that module's moduledoc "Safe mode" section).
  @core_restart_keys ~w(force safe_mode)

  defp validate_core_lifecycle_body(params) do
    with :ok <- reject_unknown_keys(params, @core_restart_keys),
         {:ok, safe_mode} <- validate_bool_key(params, "safe_mode"),
         {:ok, _force} <- validate_bool_key(params, "force") do
      {:ok, [safe_mode: safe_mode]}
    end
  end

  defp validate_bool_key(params, key) do
    case Map.fetch(params, key) do
      :error -> {:ok, false}
      {:ok, value} when is_boolean(value) -> {:ok, value}
      {:ok, _other} -> {:error, "#{key} must be a boolean"}
    end
  end

  defp core_check_action(conn) do
    supervisor_only(conn, fn ->
      case core_config_check().check() do
        :valid ->
          Envelope.send_ok(conn, %{})

        {:invalid, log} ->
          Envelope.send_error(conn, truncate_check_log(log), 400)

        {:not_running, message} ->
          Envelope.send_error(conn, message, 400)

        {:error, reason} ->
          Envelope.send_error(conn, "Config check failed: #{inspect(reason)}", 400)
      end
    end)
  end

  # `check_config`'s log is bounded only by the engine adapter's
  # generic 16MB response ceiling (security-phase6.md W3) —
  # without this, a chatty custom-integration traceback becomes a 16MB
  # JSON error body, with several unserialised copies (raw + plain +
  # stripped + encoded) alive at once on a 1GB device. `String.byte_slice/3`,
  # not `String.slice/3`: the bound is in bytes, so the cut must be too — a
  # grapheme slice of a multibyte log can land several times over the
  # stated bound (the same lesson `Vagus.Jobs.truncate_message/1` encodes
  # for job-error messages, PR #29 review). `byte_slice` also drops any
  # codepoint it would split, keeping the result valid UTF-8. Full length
  # goes to the log at :debug — this only bounds what leaves over HTTP.
  @max_check_log_bytes 65_536
  defp truncate_check_log(log) when byte_size(log) <= @max_check_log_bytes, do: log

  defp truncate_check_log(log) do
    Logger.debug(
      "Vagus.API.Router: check_config log truncated to #{@max_check_log_bytes} bytes " <>
        "(was #{byte_size(log)})"
    )

    String.byte_slice(log, 0, @max_check_log_bytes) <> "... (truncated)"
  end

  # Body validated BEFORE touching `Lifecycle` — a malformed `version` must
  # never reach the lock/pull machinery. Absent/`nil` -> `update(nil)`
  # (`Lifecycle` resolves that to `Versions.latest/1`). `backup: true` is
  # refused outright (audit E4) rather than threaded through: Vagus's
  # backup format has no concept of a Core-config folder yet
  # (`Vagus.Backup.create/1` always emits `"homeassistant" => nil,
  # "folders" => []`) — the same gap `/backups/new/partial`'s
  # `reject_homeassistant/2` already refuses for the general backup route,
  # so shipping a `backup: true` that silently backs up nothing would be
  # the more dangerous failure: a caller trusting the name gets unrecoverable
  # data loss instead of an honest 400.
  defp core_update_action(conn) do
    supervisor_only(conn, fn ->
      with {:ok, version} <- validate_core_update_version(conn.body_params),
           :ok <- validate_core_update_backup(conn.body_params),
           :ok <- permit_core_update(version) do
        run_core_update(conn, version)
      else
        {:error, message} -> Envelope.send_error(conn, message, 400)
      end
    end)
  end

  # `Lifecycle.update/2` refuses too; checking here as well keeps a
  # `background: true` caller from getting a job id for an update that can
  # only fail.
  defp permit_core_update(nil), do: :ok

  defp permit_core_update(version) do
    case Supported.permit(version, Versions.installed(core_versions_server())) do
      :ok -> :ok
      {:error, reason} -> {:error, core_lifecycle_error_message(reason)}
    end
  end

  defp validate_core_update_backup(params) do
    case Map.get(params, "backup", false) do
      false -> :ok
      true -> {:error, "Core backup not supported"}
      _other -> {:error, "backup must be a boolean"}
    end
  end

  # Same job-wrapping shape as `run_addon_update/2`: Core's update entity
  # subscribes to `home_assistant_core_update` by name (contract §4), and
  # `background: true` returns `{job_id}` with the multi-minute pull in a
  # supervised task instead of holding the request open.
  defp run_core_update(conn, version) do
    job = Jobs.create("home_assistant_core_update", nil, server: jobs_server())
    opts = [job: job, jobs_server: jobs_server()]

    if background?(conn) do
      result =
        start_job_task(job, fn ->
          finish_core_update_job(job, core_lifecycle().update(version, opts))
        end)

      send_job_task_result(conn, job, result)
    else
      result = run_with_job(job, fn -> core_lifecycle().update(version, opts) end)
      finish_core_update_job(job, result)

      case result do
        {:ok, installed} -> Envelope.send_ok(conn, %{version: installed})
        {:error, reason} -> send_core_lifecycle_error(conn, reason)
      end
    end
  end

  defp finish_core_update_job(job, {:ok, _installed}) do
    Jobs.finish(job, [], jobs_server())
  end

  defp finish_core_update_job(job, {:error, reason}) do
    message =
      case reason do
        :busy -> "a Core lifecycle operation is already in progress"
        other -> core_lifecycle_error_message(other)
      end

    Jobs.finish(
      job,
      [errors: [Jobs.error_entry("HomeAssistantUpdateError", message)]],
      jobs_server()
    )
  end

  @core_version_tag_re ~r/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/
  @core_version_max_len 128

  defp validate_core_update_version(params) do
    case Map.get(params, "version") do
      nil ->
        {:ok, nil}

      version when is_binary(version) ->
        if valid_core_version_tag?(version) do
          {:ok, version}
        else
          {:error,
           "version must be a docker-tag-shaped string (max #{@core_version_max_len} chars)"}
        end

      _not_a_string ->
        {:error, "version must be a string"}
    end
  end

  defp valid_core_version_tag?(version) do
    byte_size(version) <= @core_version_max_len and Regex.match?(@core_version_tag_re, version)
  end

  # `:busy` (the single-key `:global.trans` mutex, `Lifecycle` moduledoc) is
  # the one lifecycle error that isn't the caller's fault — a fast 409 tells
  # it to retry, rather than the 400 family every other lifecycle error uses.
  defp send_core_lifecycle_error(conn, :busy) do
    Envelope.send_error(conn, "a Core lifecycle operation is already in progress", 409)
  end

  defp send_core_lifecycle_error(conn, reason) do
    Envelope.send_error(conn, core_lifecycle_error_message(reason), 400)
  end

  defp core_lifecycle_error_message(:no_version), do: "No Core version is installed yet"

  defp core_lifecycle_error_message(:version_installed),
    do: "The requested version is already installed"

  defp core_lifecycle_error_message(:health_timeout),
    do: "Core did not become healthy in time"

  defp core_lifecycle_error_message({:pull, reason}),
    do: "Failed to pull the Core image: #{inspect(reason)}"

  defp core_lifecycle_error_message({:health_timeout, :rolled_back}),
    do: "Core update failed its health check; rolled back to the previous version"

  defp core_lifecycle_error_message({:health_timeout, :no_rollback_version}),
    do: "Core update failed its health check and there is no previous version to roll back to"

  defp core_lifecycle_error_message({:rollback_failed, reason}),
    do: "Core update failed its health check and the rollback also failed: #{inspect(reason)}"

  defp core_lifecycle_error_message({:recreate_failed, reason, :rolled_back}),
    do:
      "Failed to start the new Core version (#{inspect(reason)}): rolled back to the previous version"

  defp core_lifecycle_error_message({:recreate_failed, reason, :no_rollback_version}),
    do:
      "Failed to start the new Core version (#{inspect(reason)}): no previous version to roll back to"

  defp core_lifecycle_error_message({:unsupported_core, target, ceiling}),
    do:
      "Home Assistant Core #{target} is newer than this Vagus release was validated " <>
        "against (#{ceiling}); update Vagus first"

  defp core_lifecycle_error_message(reason), do: inspect(reason)

  defp core_lifecycle, do: Application.get_env(:vagus, :core_lifecycle, Lifecycle)
  defp core_config_check, do: Application.get_env(:vagus, :core_config_check, ConfigCheck)
  defp core_versions_server, do: Application.get_env(:vagus, :core_versions_server, Versions)

  # -- OS update (build-order #4) ----------------------------------------------

  # `POST /os/update` — see the route's comment for the auth/job-name
  # rationale. Body: optional `{"version": tag}`, validated to the same
  # tag shape as Core's (bare semver is a subset of docker-tag-shaped).
  # Only the feed's latest can be installed — the underlying library has
  # no install-specific-version API; `Vagus.OS.Updater.install/2`
  # fresh-checks and refuses a mismatch, so the 400 below quotes the
  # actual latest.
  defp os_update_action(conn) do
    case validate_core_update_version(conn.body_params) do
      {:ok, version} -> run_os_update(conn, version)
      {:error, message} -> Envelope.send_error(conn, message, 400)
    end
  end

  defp run_os_update(conn, version) do
    job = Jobs.create("os_manager_update", nil, server: jobs_server())

    if background?(conn) do
      result = start_job_task(job, fn -> run_os_install(job, version) end)
      send_job_task_result(conn, job, result)
    else
      case run_with_job(job, fn -> run_os_install(job, version) end) do
        :ok -> Envelope.send_ok(conn, %{})
        {:error, reason} -> send_os_update_error(conn, reason)
      end
    end
  end

  # The updater's install pipeline is asynchronous (download → flash →
  # graceful reboot inside the library's GenServer); this mirrors its
  # phase transitions into the job as coarse stage waypoints — same
  # discipline as `Vagus.Core.Lifecycle`'s `report_stage/3` — then
  # finishes the job on a terminal phase. On success the board reboots
  # minutes later and the job dies with the BEAM (same reality as
  # upstream HAOS — the response/reboot race is acknowledged in the
  # plan; the reboot only fires after the flash completes).
  @os_update_poll_ms 2_000
  @os_update_deadline_ms 30 * 60 * 1000

  defp run_os_install(job, version) do
    case os_backend().update(version) do
      :ok ->
        deadline = System.monotonic_time(:millisecond) + @os_update_deadline_ms
        watch_os_install(job, nil, deadline)

      {:error, reason} ->
        finish_os_update_job(job, reason)
        {:error, reason}
    end
  end

  defp watch_os_install(job, last_stage, deadline) do
    state = os_updater().state()

    cond do
      state.phase == :error ->
        finish_os_update_job(job, {:install_failed, state.last_error})
        {:error, {:install_failed, state.last_error}}

      state.phase == :idle ->
        Jobs.finish(job, [], jobs_server())
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        finish_os_update_job(job, :install_timeout)
        {:error, :install_timeout}

      true ->
        stage = os_install_stage(state.phase, last_stage)

        if stage != last_stage do
          Jobs.update(job, [stage: stage, progress: os_install_progress(stage)], jobs_server())
        end

        Process.sleep(@os_update_poll_ms)
        watch_os_install(job, stage, deadline)
    end
  end

  # `:installing` is the library's synthetic "state call timed out
  # mid-install" phase — blind, so keep whatever stage was last reported.
  defp os_install_stage(:installing, last_stage), do: last_stage
  defp os_install_stage(:flashing, _last), do: "flash"
  defp os_install_stage(_downloading_or_checking, _last), do: "download"

  defp os_install_progress("download"), do: 25
  defp os_install_progress("flash"), do: 75
  defp os_install_progress(_other), do: 0

  defp finish_os_update_job(job, reason) do
    Jobs.finish(
      job,
      [errors: [Jobs.error_entry("HassOSUpdateError", os_update_error_message(reason))]],
      jobs_server()
    )
  end

  # `:busy` and `:no_release_cached` are retry-later states (409); the
  # rest are the caller's-request/environment 400 family — same split as
  # `send_core_lifecycle_error/2`.
  defp send_os_update_error(conn, reason) when reason in [:busy, :no_release_cached] do
    Envelope.send_error(conn, os_update_error_message(reason), 409)
  end

  defp send_os_update_error(conn, reason) do
    Envelope.send_error(conn, os_update_error_message(reason), 400)
  end

  defp os_update_error_message(:busy), do: "an OS update operation is already in progress"

  defp os_update_error_message(:no_release_cached),
    do: "no firmware release is known yet; check for updates first"

  defp os_update_error_message({:check_failed, reason}),
    do: "the update check failed: #{inspect(reason)}"

  defp os_update_error_message({:version_mismatch, latest}),
    do: "only the latest version (#{latest}) can be installed"

  defp os_update_error_message(:no_asset_for_target),
    do: "the latest release has no firmware asset for this board"

  defp os_update_error_message({:insufficient_space, needed, free}),
    do: "not enough free disk space for the download (need #{needed} bytes, have #{free})"

  defp os_update_error_message(:free_space_unknown),
    do: "free disk space for the download could not be read in time; see the log"

  defp os_update_error_message(:not_supported),
    do: "os/update is not supported on this backend"

  # nerves_github_updater >= 0.2 refuses to re-flash the version already
  # running (a no-op that would still download, flash and reboot).
  defp os_update_error_message({:install_failed, {:reinstall_refused, tag}}),
    do: "the firmware install failed: version #{tag} is already installed"

  defp os_update_error_message({:install_failed, reason}),
    do: "the firmware install failed: #{inspect(reason)}"

  defp os_update_error_message(:install_timeout),
    do: "the firmware install did not finish in time; see the log"

  defp os_update_error_message(reason), do: inspect(reason)

  # Same module seam `Vagus.OS.Updater` itself resolves — router tests
  # stub the state/0 poll without starting the library GenServer. The
  # default on :host/test (no server running) answers an idle-shaped
  # snapshot, which reads as an already-finished install.
  defp os_updater, do: Application.get_env(:vagus, :os_updater_mod, NervesGithubUpdater.Updater)

  # Resolved at runtime (unlike every other `Backend.os()` call site,
  # which is fine with the compile-time choice) — deliberately: with the
  # compile-time module the type checker narrows a host build to
  # `Vagus.Backend.OS.HostStub`, whose `update/1` only ever returns
  # `{:error, :not_supported}`, and flags `run_os_install/2`'s `:ok`
  # branch as unreachable. The runtime read keeps the dispatch dynamic
  # (and doubles as a test seam, same shape as `core_lifecycle/0`).
  defp os_backend, do: Application.get_env(:vagus, :os_backend, Backend.os())

  # The response has already gone out by the time this runs (see the
  # moduledoc above the reboot/shutdown routes) — a failed backend call has
  # nowhere left to report to but the log, and since it's running inside a
  # bare `Task.start/1` an uncaught exception would otherwise just crash
  # that throwaway process silently instead of being visible in RingLogger.
  defp run_host_action(action, backend_call) do
    backend_call.()
  rescue
    exception ->
      Logger.error(
        "Vagus.API.Router: host/#{action} backend call failed:\n" <>
          Exception.format(:error, exception, __STACKTRACE__)
      )
  end

  # -- logs helpers ----------------------------------------------------------

  # Send a plain-text log body (§A5): the required headers, then the plain +
  # (optionally) de-colored container logs. No container / an engine error is an
  # honestly-empty 200, not a failure — a log poll must not error. `?lines=N`
  # tails, `?no_colors` strips ANSI.
  defp send_logs(conn, ref, opts \\ []) do
    conn = fetch_query_params(conn)

    case logs_accept(conn) do
      :error ->
        Envelope.send_error(conn, "Accept must be text/plain, text/x-log or */*", 400)

      {:ok, accept_verbose?} ->
        lines = log_lines(conn)
        verbose = accept_verbose? or Map.has_key?(conn.query_params, "verbose")

        no_colors =
          Map.has_key?(conn.query_params, "no_colors") or Keyword.get(opts, :no_colors, false)

        body = log_body(ref, lines, no_colors, verbose)

        conn
        |> put_resp_header("x-first-cursor", "0")
        |> put_resp_header("x-accel-buffering", "no")
        |> put_resp_content_type("text/plain")
        |> send_resp(200, body)
        |> halt()
    end
  end

  # §A5: `Accept` (when present) must be text/plain, text/x-log or `*/*`,
  # else 400; text/x-log additionally selects the verbose line format.
  defp logs_accept(conn) do
    case get_req_header(conn, "accept") do
      [] ->
        {:ok, false}

      [accept | _rest] ->
        types =
          accept
          |> String.split(",")
          |> Enum.map(fn t ->
            t |> String.split(";") |> hd() |> String.trim() |> String.downcase()
          end)

        cond do
          "text/x-log" in types -> {:ok, true}
          Enum.any?(types, &(&1 in ["text/plain", "*/*"])) -> {:ok, false}
          true -> :error
        end
    end
  end

  defp log_body(nil, _lines, _no_colors, _verbose), do: ""

  # Native "virtual add-ons" have no container — serve the broker's telemetry log
  # buffer (already text/plain, one entry per line) instead of engine logs.
  # Verbose for native/broker lines is the plain line with the host/ident
  # prefix (no per-line source timestamp exists — documented approximation).
  defp log_body(ref, lines, no_colors, verbose) do
    if Native.running?(ref) do
      raw = Native.logs(ref, lines: lines)

      if verbose do
        Enum.map_join(raw, "\n", &Logs.verbose_line(&1, log_host(), ref))
      else
        Enum.join(raw, "\n")
      end
    else
      # verbose rides the engine's own per-line RFC3339 stamps (timestamps: true).
      case Engine.logs(ref, tail: lines, timestamps: verbose) do
        {:ok, text} -> text |> maybe_strip(no_colors) |> maybe_verbose_body(ref, verbose)
        {:error, _reason} -> ""
      end
    end
  end

  defp maybe_verbose_body(text, _ref, false), do: text

  defp maybe_verbose_body(text, ref, true) do
    host = log_host()

    text
    |> String.split("\n")
    |> Enum.map_join("\n", fn
      "" -> ""
      line -> Logs.verbose_line(line, host, ref)
    end)
  end

  defp log_host do
    {:ok, host} = :inet.gethostname()
    to_string(host)
  end

  # bootid `0` (or this device's literal single boot id) is the current
  # boot; any other offset/id has no journal behind it — honest empty.
  defp boot_ref("0", ref), do: ref
  defp boot_ref("vagus", ref), do: ref
  defp boot_ref(_other, _ref), do: nil

  defp log_lines(conn) do
    case Integer.parse(Map.get(conn.query_params, "lines", "100")) do
      {n, _} when n >= 2 -> n
      _ -> 100
    end
  end

  # -- follow (live streaming) helpers ---------------------------------------

  # §A5 `/logs/follow`: required headers, chunked 200, then hold the
  # connection streaming the source until it ends, the client disconnects
  # (`chunk/2 → {:error, _}`, the ingress_proxy pattern), or the idle window
  # elapses. A nil/unavailable source streams an honest empty body and
  # closes — a log poll must not error (matches send_logs/3).
  defp follow_logs(conn, ref, opts \\ []) do
    conn = fetch_query_params(conn)

    case logs_accept(conn) do
      :error ->
        Envelope.send_error(conn, "Accept must be text/plain, text/x-log or */*", 400)

      {:ok, accept_verbose?} ->
        do_follow_logs(conn, ref, accept_verbose?, opts)
    end
  end

  defp do_follow_logs(conn, ref, accept_verbose?, opts) do
    lines = log_lines(conn)
    verbose = accept_verbose? or Map.has_key?(conn.query_params, "verbose")

    fmt = %{
      no_colors:
        Map.has_key?(conn.query_params, "no_colors") or Keyword.get(opts, :no_colors, false),
      verbose: verbose,
      host: log_host(),
      ident: ref || "host",
      buf: ""
    }

    conn =
      conn
      |> put_resp_header("x-first-cursor", "0")
      |> put_resp_header("x-accel-buffering", "no")
      |> put_resp_content_type("text/plain")
      |> send_chunked(200)

    case follow_source(ref, lines, verbose) do
      :none ->
        halt(conn)

      {:native, logs_pid, backfill} ->
        case write_backfill(conn, backfill, fmt) do
          {:ok, conn} ->
            stream_loop(conn, {:native, logs_pid}, fmt)

          {:error, _reason} ->
            teardown({:native, logs_pid})
            halt(conn)
        end

      {:engine, _follow_pid} = source ->
        stream_loop(conn, source, fmt)
    end
  end

  defp follow_source(nil, _lines, _verbose), do: :none

  defp follow_source(ref, lines, verbose) do
    if Native.running?(ref) do
      case Native.logs_server(ref) do
        nil ->
          :none

        logs_pid ->
          # Subscribe BEFORE tailing so no line is lost between backfill and
          # live; both calls hit the SAME pid (not a fresh logs_server
          # lookup — a broker restart between the two would split them
          # across incarnations; Copilot review, PR #6) and serialize
          # through that GenServer, so the worst case is one line appearing
          # in both (preferred over a silent gap).
          :ok = Native.Logs.subscribe(logs_pid)
          {:native, logs_pid, Native.Logs.tail(logs_pid, lines)}
      end
    else
      # Linked on purpose: if this request process dies abnormally, the link
      # (plus the streamer's own owner monitor) guarantees the held engine
      # connection dies with it. Backfill rides the stream (tail=N); verbose
      # rides the engine's per-line stamps (timestamps=true).
      case Engine.follow_logs(ref, self(), tail: lines, timestamps: verbose) do
        {:ok, pid} -> {:engine, pid}
        {:error, _reason} -> :none
      end
    end
  end

  defp write_backfill(conn, [], _fmt), do: {:ok, conn}

  defp write_backfill(conn, lines, fmt) do
    chunk(conn, Enum.map_join(lines, "", &render_line(&1, fmt)))
  end

  defp stream_loop(conn, source, fmt) do
    receive do
      {:log_chunk, data} ->
        {out, fmt} = render_stream(data, fmt)
        deliver_chunk(conn, out, source, fmt, _ack? = true)

      {:native_log, line} ->
        deliver_chunk(conn, render_line(line, fmt), source, fmt, _ack? = false)

      :log_eof ->
        flush_tail(conn, fmt)
    after
      follow_idle_ms() ->
        teardown(source)
        flush_tail(conn, fmt)
    end
  end

  # An all-buffered (verbose partial-line) chunk still needs its ack or the
  # engine's streamer would stall waiting for one.
  defp deliver_chunk(conn, "", source, fmt, ack?) do
    if ack?, do: Engine.ack_logs(source_pid(source))
    stream_loop(conn, source, fmt)
  end

  defp deliver_chunk(conn, data, source, fmt, ack?) do
    case chunk(conn, data) do
      {:ok, conn} ->
        if ack?, do: Engine.ack_logs(source_pid(source))
        stream_loop(conn, source, fmt)

      {:error, _reason} ->
        # The client hung up mid-stream — tear the source down so the held
        # engine connection / broker subscription doesn't leak (risk #2).
        teardown(source)
        halt(conn)
    end
  end

  # Verbose mode may hold a final partial line; write it before closing.
  defp flush_tail(conn, %{buf: ""}), do: halt(conn)

  defp flush_tail(conn, %{buf: buf} = fmt) do
    case chunk(conn, render_line(buf, %{fmt | buf: ""})) do
      {:ok, conn} -> halt(conn)
      {:error, _reason} -> halt(conn)
    end
  end

  defp source_pid({_kind, pid}), do: pid

  # Unlinked first: the streamer is linked to this request process, which
  # must outlive it.
  defp teardown({:engine, pid}) do
    Process.unlink(pid)
    Process.exit(pid, :shutdown)
    :ok
  end

  # Best-effort like the engine branch: the broker (and its Logs process)
  # can restart/stop while a follow is open — unsubscribing a dead server
  # exits :noproc, and the subscription died with the server anyway.
  defp teardown({:native, logs_pid}) do
    Native.Logs.unsubscribe(logs_pid)
  catch
    :exit, _ -> :ok
  end

  # Plain mode passes engine chunks through untouched (bar the ANSI strip —
  # NOTE: an escape split across two chunks can evade it; cosmetic, accepted).
  # Verbose mode line-buffers so the §A5 prefix lands on whole lines even
  # when engine chunks split them; the buffered remainder is capped so a
  # no-newline stream can't balloon memory.
  defp render_stream(data, %{verbose: false} = fmt) do
    {maybe_strip(data, fmt.no_colors), fmt}
  end

  defp render_stream(data, fmt) do
    buffer = fmt.buf <> maybe_strip(data, fmt.no_colors)
    parts = String.split(buffer, "\n")
    {complete, [rest]} = Enum.split(parts, length(parts) - 1)

    out =
      Enum.map_join(complete, "", fn
        "" -> "\n"
        line -> render_line(line, fmt)
      end)

    if byte_size(rest) > Logs.max_pending() do
      {out <> render_line(rest, fmt), %{fmt | buf: ""}}
    else
      {out, %{fmt | buf: rest}}
    end
  end

  defp render_line(line, %{verbose: true} = fmt) do
    Logs.verbose_line(line, fmt.host, fmt.ident) <> "\n"
  end

  defp render_line(line, _fmt), do: line <> "\n"

  defp maybe_strip(data, true), do: Logs.strip_ansi(data)
  defp maybe_strip(data, false), do: data

  # Test seam: production keeps a quiet-but-healthy follow open for 15 min
  # (aligned with Bandit's read_timeout, api/supervisor.ex); tests shrink it
  # so the otherwise-endless native stream ends deterministically.
  defp follow_idle_ms, do: Application.get_env(:vagus, :follow_idle_ms, 900_000)

  # -- stats helpers ---------------------------------------------------------

  # Real engine stats for `ref`, or all-zeros when there's no container
  # configured/running (honest idle) — a stats poll must never error.
  defp container_stats(nil), do: Stats.zero()

  # Native add-ons have no container to poll — derive stats from the broker
  # subtree's processes (same shape) instead of `Engine.stats`.
  defp container_stats(ref) do
    if Native.running?(ref) do
      Native.stats(ref)
    else
      case Engine.stats(ref) do
        {:ok, stats} -> stats
        {:error, _reason} -> Stats.zero()
      end
    end
  end

  defp core_container, do: Application.get_env(:vagus, :core_container)
  defp supervisor_container, do: Application.get_env(:vagus, :supervisor_container)

  # -- store helpers ---------------------------------------------------------

  defp store_info_data do
    %{addons: store_addon_summaries(), repositories: store_repositories()}
  end

  defp store_addon_summaries do
    Store.catalog()
    |> Enum.map(fn {slug, entry} ->
      installed = installed_entry(slug)
      StoreView.summary(slug, entry, installed?(installed), installed_version(installed))
    end)
  end

  # Store slugs and installed slugs share one namespace (`core_mosquitto` is
  # both). `GET /store/addons` renders the whole catalog, and a slug that is
  # not installed still costs `App.info/1` a State call, so ask once per slug,
  # not once per question.
  defp installed_entry(store_slug) do
    case App.info(store_slug) do
      {:ok, entry} -> entry
      :error -> nil
    end
  end

  defp installed?(nil), do: false
  defp installed?(_entry), do: true

  # The version of the locally installed copy, or nil if it isn't installed.
  #
  # An installed entry's `config` is the one captured at install time —
  # an app's process replaces it only by an install or an update, never from
  # the store catalog, so `config.version` is the installed version by
  # construction, with no second field to keep in sync.
  defp installed_version(nil), do: nil
  defp installed_version(%{config: %{version: version}}), do: version

  # What the store currently advertises for an installed add-on: its version
  # and its asset presence flags, in ONE catalog lookup. A detached add-on
  # (installed, but its repository no longer lists it) yields `nil` + `%{}`,
  # which renders as "no update available" and "no assets" rather than as an
  # error.
  defp store_facts(store_slug) do
    case Store.get(store_slug) do
      {:ok, %{config: %{version: version}} = entry} ->
        {version, Map.get(entry, :assets) || %{}}

      # A default app no store lists is offered what `App.update/2` would install.
      :error ->
        case App.latest_config(store_slug) do
          {:ok, %{version: version}} -> {version, %{}}
          :error -> {nil, %{}}
        end
    end
  end

  # The Repository wire shape (slug/name/source/url/maintainer, all strings).
  defp store_repositories do
    Enum.map(Store.repositories(), &StoreView.repository/1)
  end

  # Shared by all three `/store/repositories/:slug...` routes — same message
  # whether the slug never existed (GET/DELETE/repair) or was just removed.
  defp repository_not_found(conn, slug) do
    Envelope.send_error(conn, "Repository #{slug} does not exist in the store", 404)
  end

  # `{:error, :busy}` (the reload mutex `Vagus.Addon.Store`'s moduledoc
  # documents, shared by `reload/1` and every repository mutation) — mirrors
  # `send_core_lifecycle_error/2`'s "second caller doesn't queue" 409, not a
  # per-mutation message, since none of the three ever ran.
  defp send_store_busy(conn) do
    Envelope.send_error(conn, "a store operation is already in progress", 409)
  end

  # `{"repository": str}`, PREVENT_EXTRA — same `reject_unknown_keys/2`
  # convention `validate_supervisor_options/1` uses. A missing key and a
  # non-string value share one message (D8): upstream's own wording for "not a
  # repository string" is what the frontend surfaces either way.
  defp validate_add_repository(params) do
    with :ok <- reject_unknown_keys(params, @store_add_repository_keys) do
      case Map.get(params, "repository") do
        repository when is_binary(repository) -> {:ok, repository}
        _other -> {:error, "No valid repository format!"}
      end
    end
  end

  # -- store asset helpers (P2-A P4) ------------------------------------------

  # icon/logo: `image/png` + bytes, or upstream's exact absent shape.
  defp send_image_asset(conn, slug, kind) do
    conn = security_headers(conn, kind)

    with {:ok, id, handle} <- resolve_asset(slug),
         {:ok, binary} <- Assets.get(id, kind, handle) do
      conn |> put_resp_content_type("image/png", nil) |> send_resp(200, binary) |> halt()
    else
      _not_found -> missing_image_asset(conn, kind, slug)
    end
  end

  defp missing_image_asset(conn, kind, slug) do
    conn
    |> put_resp_content_type("application/octet-stream", nil)
    |> send_resp(400, "No #{asset_label(kind)} found for addon #{slug}!")
    |> halt()
  end

  # changelog/documentation: `text/plain`, ALWAYS 200 (see the route
  # comments above for the upstream rationale).
  defp send_text_asset(conn, slug, kind) do
    supervisor_only(conn, fn ->
      conn = security_headers(conn, kind)

      with {:ok, id, handle} <- resolve_asset(slug),
           {:ok, binary} <- Assets.get(id, kind, handle) do
        conn |> put_resp_content_type("text/plain") |> send_resp(200, binary) |> halt()
      else
        _not_found -> missing_text_asset(conn, kind, slug)
      end
    end)
  end

  defp missing_text_asset(conn, kind, slug) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, "No #{asset_label(kind)} found for addon #{slug}!")
    |> halt()
  end

  defp asset_label(:icon), do: "icon"
  defp asset_label(:logo), do: "logo"
  defp asset_label(:changelog), do: "changelog"
  defp asset_label(:documentation), do: "documentation"

  # `X-Content-Type-Options: nosniff` on every asset response; icon/logo also
  # get a restrictive CSP. Defence in depth behind `Assets.put/4`'s magic-byte
  # check: `nosniff` alone doesn't help if the declared type is wrong, and the
  # magic-byte check alone doesn't help against a PNG/HTML polyglot that still
  # starts with a valid PNG signature.
  defp security_headers(conn, kind) when kind in [:icon, :logo] do
    conn
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
  end

  defp security_headers(conn, _kind) do
    put_resp_header(conn, "x-content-type-options", "nosniff")
  end

  # Installed add-ons are recorded under the STORE slug (`handle_install`
  # rewrites `config.slug` before persisting — see `Vagus.Addon.Store`'s
  # moduledoc), so `slug` here is already a store slug regardless of which of
  # the four routes it came in on, and `Store.get/1` is the exact lookup.
  # `Assets.id/1` then derives the `{repo_slug, addon_slug}` pair the asset
  # store is actually keyed on from the resolved catalog entry.
  #
  # A detached add-on (installed, but its repository no longer lists it under
  # this slug) simply isn't in the catalog, so this reports `:error` exactly
  # like a slug that was never installed — matching upstream's `with_icon =
  # False` when `app_store is None`. A bogus/traversal slug never reaches
  # `Assets` at all: it just fails this `Store.get/1` lookup.
  # One `Store` round-trip, not two — these routes take no token, so every
  # request is unauthenticated load on the singleton. See
  # `Vagus.Addon.Store.asset_lookup/2`.
  defp resolve_asset(slug), do: Store.asset_lookup(slug)

  # The add-on's README.md as a string, for the `long_description` the frontend
  # renders as the body of its page. Read per detail request rather than held
  # in the catalog: it is the largest asset an add-on ships, only two routes
  # want it, and in `:disk` mode holding 80 of them resident is exactly what
  # that mode exists to avoid. A missing README (or a detached add-on, which
  # has no store entry to look one up from) is `nil`, same as upstream.
  defp long_description(slug) do
    with {:ok, id, handle} <- resolve_asset(slug),
         {:ok, binary} <- Assets.get(id, :readme, handle) do
      utf8_scrub(binary)
    else
      _absent -> nil
    end
  end

  # A README arrives as whatever bytes a third-party repository tarball
  # carried, and this one goes into a **JSON** response — `Jason.encode!/1`
  # raises on invalid UTF-8, which would turn one add-on's Latin-1 README into
  # a 500 on its store page. The other text assets are served as `text/plain`
  # and never hit an encoder, so this is the only read that needs it.
  #
  # Replace rather than reject: upstream reads the file with
  # `errors="replace"` (`AppModel.long_description`), so a README with a few
  # bad bytes still renders, minus those bytes. Dropping to `nil` would blank
  # a page that upstream shows. One U+FFFD per bad byte, matching Python.
  defp utf8_scrub(binary) when is_binary(binary) do
    if String.valid?(binary), do: binary, else: binary |> scrub_bytes([])
  end

  defp scrub_bytes(<<>>, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp scrub_bytes(<<char::utf8, rest::binary>>, acc),
    do: scrub_bytes(rest, [<<char::utf8>> | acc])

  defp scrub_bytes(<<_bad::8, rest::binary>>, acc), do: scrub_bytes(rest, ["�" | acc])

  # -- addon lifecycle helpers ------------------------------------------------

  # Keys `Vagus.Addon.Info.render/4` emits that upstream's LIST shape does not,
  # and that carry a secret (audit A7):
  #
  #   * `options` — the effective, merged user options: saved passwords, API
  #     keys, tokens.
  #   * `ingress_entry`/`ingress_url` — both embed the add-on's live
  #     `ingress_token`, the capability `/ingress/{token}/…` is authenticated
  #     by. `GET /addons/{slug}/info` refuses to hand that over for another
  #     add-on (`resolve_info_slug/2`); the plural route was handing over
  #     everyone's.
  #
  # `_list_apps_data/0` (`supervisor/api/apps.py`) emits none of the three, to
  # ANY caller, so this is unconditional rather than caller-dependent — one
  # rule, no tier to get wrong. The rest of the superset stays: Vagus has
  # shipped it on this route for months with Core healthy on both boards, so
  # extra fields are proven harmless, whereas trimming to upstream's exact 18
  # would be the risky direction for a frontend nobody has re-tested.
  @list_secret_keys ~w(options ingress_entry ingress_url)

  # `GET /addons` entry: `/addons/{slug}/info`'s shape minus the three above.
  defp addon_list_entry(%{config: config, state: state} = entry) do
    config
    |> Vagus.Addon.Info.render(state, live_options(entry), info_settings(entry))
    |> Map.drop(@list_secret_keys)
  end

  # What an add-on's options ARE right now: the config's defaults with the
  # user's saved options merged over them (`App.options` upstream, same
  # deepmerge).
  #
  # NOT `/data/options.json`. That file is an *output* — the app's start
  # writes it for the container — so reading it back reports whatever the
  # add-on was last started with: the config defaults for an add-on that has
  # never run, and stale values for one whose options changed since. The
  # Configuration page re-renders from this field right after saving, so a
  # save the user just made came back as the default and the form appeared to
  # clear itself.
  defp live_options(%{config: config, user_options: user_options}) do
    OptionsSchema.merge(config.options, user_options || %{})
  end

  # `Vagus.Addon.Info.render/4`'s `settings` param: the State entry's
  # ingress/watchdog fields (minus `config`/`state`/`user_options`), plus the
  # store's current version so `update_available` can be real and its asset
  # flags so the frontend knows to fetch the icon.
  defp info_settings(%{config: config} = entry) do
    {version_latest, assets} = store_facts(config.slug)

    entry
    |> Map.take([
      :ingress_token,
      :ingress_port,
      :ingress_panel,
      :watchdog,
      :boot,
      :auto_update,
      :protected,
      :ip
    ])
    |> Map.put(:version_latest, version_latest)
    |> Map.put(:assets, assets)
    |> Map.put(:ports, Map.get(entry, :ports) || %{})
  end

  # Installed first, as upstream's `AppManager.install` checks: an app no
  # store lists, a default or Vagus's own panel, is still already installed.
  defp handle_install(conn, slug) do
    if conn.assigns.caller == :supervisor do
      case App.info(slug) do
        {:ok, %{config: installed}} ->
          Envelope.send_error(conn, "App #{installed.name} is already installed", 400)

        :error ->
          install_from_store(conn, slug)
      end
    else
      Envelope.send_error(conn, "unauthorized", 403)
    end
  end

  defp install_from_store(conn, slug) do
    case Store.get(slug) do
      {:ok, %{config: entry_config}} ->
        # The store entry's own `config.slug` is the add-on's bare slug
        # (e.g. "mosquitto"); installed add-ons run under the store slug
        # (e.g. "core_mosquitto" — see `Vagus.Addon.Store`'s moduledoc).
        config = %{entry_config | slug: slug}

        case Availability.check(config) do
          {true, nil} ->
            do_install(conn, config)

          {false, reason} ->
            # Refused BEFORE any image pull (audit G1) — upstream's own
            # `_validate_availability` runs at the very top of install,
            # for the same reason: a pull for the wrong architecture is a
            # slow, confusing way to fail something `arch`/`machine`/
            # `homeassistant` already answer for free.
            Envelope.send_error(conn, reason, 400)
        end

      :error ->
        Envelope.send_error(conn, "Addon #{slug} does not exist in the store", 404)
    end
  end

  defp do_install(conn, config) do
    case App.install(config) do
      :ok ->
        Envelope.send_ok(conn, %{})

      # Upstream's `AppAlreadyInstalledError` wording, which names the app.
      {:error, :already_installed} ->
        Envelope.send_error(conn, "App #{config.name} is already installed", 400)

      {:error, reason} ->
        {status, message} = app_failure(reason)
        Envelope.send_error(conn, message, status)
    end
  end

  # `POST /store/addons/{slug}/update` (+ the `/update/{version}` and legacy
  # `/addons/...` forms). Body is `{"backup": bool?, "background": bool?}`;
  # unknown keys are ignored, matching the aiohttp tolerance the request
  # parsing already assumes elsewhere in this router.
  defp handle_update(conn, slug) do
    supervisor_only(conn, fn ->
      cond do
        not valid_slug?(slug) ->
          Envelope.send_error(conn, "Addon #{slug} does not exist", 404)

        # Upstream raises APIForbidden when an add-on asks to update itself.
        #
        # NOT REACHABLE, and deliberately kept anyway: `supervisor_only/2`
        # above already rejects every add-on caller, so this cannot fire while
        # that holds. It is also why there is no test for it — an add-on
        # caller gets 403 from `supervisor_only/2` regardless, so such a test
        # would pass with this clause deleted and prove nothing. Kept as an
        # explicit statement of the contract in case this route's auth tier is
        # ever widened.
        self_update?(conn, slug) ->
          # Upstream's own wording, in its V1 "addon" form (dev-HEAD says
          # "App" only because of the in-flight rename):
          # `APIForbidden(f"App {app.slug} can't update itself!")`.
          Envelope.send_error(conn, "Addon #{slug} can't update itself!", 403)

        true ->
          run_addon_update(conn, slug)
      end
    end)
  end

  # The job wraps both the sync and the background path (upstream's decorator
  # does the same): Core's update entity subscribes to `addon_manager_update`
  # by name + slug reference regardless of who initiated the update, so the
  # progress bar moves either way (audit B4/B5). `background: true` returns
  # `{job_id}` immediately and the work runs in a supervised task — the 400 it
  # replaces was locked as correct only while there was no jobs API.
  defp run_addon_update(conn, slug) do
    job = Jobs.create("addon_manager_update", slug, server: jobs_server())
    opts = [backup: backup?(conn), job: job, jobs_server: jobs_server()]

    if background?(conn) do
      result =
        start_job_task(job, fn ->
          finish_addon_update_job(job, slug, App.update(slug, opts))
        end)

      send_job_task_result(conn, job, result)
    else
      result = run_with_job(job, fn -> App.update(slug, opts) end)
      finish_addon_update_job(job, slug, result)
      send_update_result(conn, slug, result)
    end
  end

  defp finish_addon_update_job(job, _slug, {:ok, _result}) do
    Jobs.finish(job, [], jobs_server())
  end

  defp finish_addon_update_job(job, slug, {:error, reason}) do
    {_status, message} = update_failure(slug, reason)
    Jobs.finish(job, [errors: [Jobs.error_entry("AddonsError", message)]], jobs_server())
  end

  defp self_update?(conn, slug), do: match?({:addon, %{slug: ^slug}}, conn.assigns.caller)

  defp background?(conn), do: Map.get(conn.body_params, "background") == true
  defp backup?(conn), do: Map.get(conn.body_params, "backup") == true

  defp send_update_result(conn, _slug, {:ok, _result}), do: Envelope.send_ok(conn, %{})

  defp send_update_result(conn, slug, {:error, reason}) do
    {status, message} = update_failure(slug, reason)
    Envelope.send_error(conn, message, status)
  end

  # "It isn't there" is 404, everything else, `:busy` included as upstream
  # has it, is a 400 with an honest message. Shared between the HTTP response
  # and the job's error entry so the two never tell different stories about
  # the same failure.
  defp update_failure(slug, :busy), do: {400, busy_message(slug)}

  defp update_failure(slug, reason) when reason in [:not_installed, :not_found],
    do: {404, "Addon #{slug} is not installed"}

  defp update_failure(slug, :not_in_store),
    do: {404, "Addon #{slug} is no longer available in the store"}

  defp update_failure(_slug, {:persist, _reason} = reason), do: app_failure(reason)

  defp update_failure(_slug, {:backup_not_stored, reason}),
    do: {500, "The update succeeded, but its backup could not be stored: #{inspect(reason)}"}

  defp update_failure(_slug, other), do: {400, update_error_message(other)}

  defp update_error_message(:no_update_available), do: "No update available for this addon"

  # `reason` is already a human-readable string from `OptionsSchema`
  # (`{:error, String.t()}`), so `inspect/1` would only wrap it in escaped
  # quotes in the API response.
  defp update_error_message({:invalid_options, reason}),
    do: "Options are not valid for the new version: #{reason}"

  defp update_error_message({:pull, reason}),
    do: "Failed to pull the addon image: #{inspect(reason)}"

  defp update_error_message({:stop, reason}),
    do: "Failed to stop the addon before updating: #{inspect(reason)}"

  defp update_error_message({:backup_failed, reason}),
    do: "Pre-update backup failed, addon left untouched: #{inspect(reason)}"

  defp update_error_message({:rolled_back, cause}),
    do: "Update failed (#{inspect(cause)}); the previous version was restored"

  defp update_error_message({:rollback_failed, reason}),
    do: "Update failed AND the rollback failed (#{inspect(reason)}); the addon is stopped"

  defp update_error_message(other), do: inspect(other)

  # Shared caller guard + result mapping for start/stop/restart/uninstall —
  # all four share the same `:ok | {:ok, _} | {:error, :not_found} |
  # {:error, reason}` result shape.
  #
  # `resolve_info_slug/2` rather than `supervisor_only/2` (audit A3): upstream's
  # `api_bypass` is `/addons/self/(?!security|update)[^/]+` (`security.py`
  # L97), so an add-on may start, stop, restart, reconfigure and uninstall
  # **itself** using the literal slug `self`, and `Vagus.API.Tiers` admits
  # exactly that path. Any other slug from an add-on caller is `:supervisor`
  # in the table, so this resolver only ever sees `self` or Core — but it is
  # what maps `self` onto the caller's own slug, and it is the guard if the
  # table is ever widened. Core still reaches any slug.
  defp lifecycle_action(conn, slug, fun) do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} ->
        case fun.(resolved) do
          :ok ->
            Envelope.send_ok(conn, %{})

          {:ok, _} ->
            Envelope.send_ok(conn, %{})

          {:error, :not_found} ->
            Envelope.send_error(conn, "Addon #{resolved} does not exist", 404)

          {:error, :busy} ->
            Envelope.send_error(conn, busy_message(resolved), 400)

          {:error, :protected} ->
            Envelope.send_error(conn, protected_message(resolved), 400)

          {:error, reason} ->
            {status, message} = app_failure(reason)
            Envelope.send_error(conn, message, status)
        end

      {:error, :forbidden} ->
        Envelope.send_error(conn, "unauthorized", 403)
    end
  end

  defp refuse_unsupported(conn, slug, message) do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} ->
        case App.info(resolved) do
          {:ok, %{config: config}} -> Envelope.send_error(conn, message.(config), 400)
          :error -> Envelope.send_error(conn, "Addon #{resolved} does not exist", 404)
        end

      {:error, :forbidden} ->
        Envelope.send_error(conn, "unauthorized", 403)
    end
  end

  # Upstream's per-app job group refuses a second job outright.
  defp busy_message(slug), do: "Another job is running for job group app_#{slug}"

  @protected_message "The agent apps are protected: they cannot be stopped, " <>
                       "restarted or uninstalled, nor their boot or watchdog changed"

  defp protected_message(slug) do
    if slug == AdminPanel.slug(),
      do:
        "App #{AdminPanel.name()} is part of the device: it cannot be stopped or " <>
          "restarted, nor its boot or watchdog changed",
      else: @protected_message
  end

  @restore_protected_message "The agent orchestrator app cannot be restored: " <>
                               "its live session would be overwritten"

  defp restore_system_app_message,
    do: "App #{AdminPanel.name()} is part of the device and cannot be restored"

  # The container did what was asked; the host failed to record it or to
  # clean up after it, which is no fault of the request.
  defp app_failure({:persist, reason}),
    do: {500, "The app's state could not be saved: #{inspect(reason)}"}

  defp app_failure({:remove_data_dir, reason}),
    do: {500, "The app was uninstalled but its data could not be removed (#{inspect(reason)})"}

  defp app_failure(:protected), do: {400, @protected_message}

  defp app_failure(:system_app),
    do: {400, "App #{AdminPanel.name()} is part of the device and cannot be uninstalled"}

  defp app_failure(reason), do: {400, inspect(reason)}

  # Same `self`-resolution as `lifecycle_action/3` — `/addons/self/options` is
  # one segment, so upstream bypasses it. Note the deliberate asymmetry with
  # `handle_addon_options_validate/2` below, which stays supervisor-only:
  # `/addons/self/options/validate` is *two* segments and so falls outside
  # `[^/]+`. That is upstream's own shape, not an oversight here.
  defp handle_addon_options(conn, slug) do
    case resolve_info_slug(slug, conn.assigns.caller) do
      {:ok, resolved} ->
        case App.info(resolved) do
          :error ->
            Envelope.send_error(conn, "Addon #{resolved} does not exist", 404)

          {:ok, %{config: config}} ->
            if App.refused?(resolved),
              do: send_refused(conn, resolved),
              else: apply_addon_options(conn, resolved, config, conn.body_params)
        end

      {:error, :forbidden} ->
        Envelope.send_error(conn, "unauthorized", 403)
    end
  end

  # Same auth and same lookup as `handle_addon_options/2` — this is a dry run
  # of that route, so anything it would reject must be rejected here too.
  defp handle_addon_options_validate(conn, slug) do
    if conn.assigns.caller == :supervisor do
      case App.info(slug) do
        :error ->
          Envelope.send_error(conn, "Addon #{slug} does not exist", 404)

        {:ok, entry} ->
          conn
          |> Envelope.send_ok(validate_options_report(entry, conn.body_params))
      end
    else
      Envelope.send_error(conn, "unauthorized", 403)
    end
  end

  # `POST /addons/{slug}/security`, the `protected` setter (§A1.5).
  #
  # Supervisor-only, deliberately stricter than upstream's admin role. The
  # obvious alternative — `resolve_info_slug/2`, as `handle_addon_options/2`
  # uses — would let an `hassio_role: admin` add-on turn off *its own*
  # protection by naming its own slug, which is the one direction that is a
  # privilege escalation rather than a convenience: protection is what gates
  # `full_access`, `host_pid` and `docker_api`. `Vagus.API.Tiers` already
  # refuses the `/addons/self/security` spelling for every add-on token
  # (`tiers.ex`'s first `api_bypass` override); resolving by slug here would
  # have made that guard trivially bypassable. Its
  # `["addons", :_, "security"]` row (`caller: :supervisor`) refuses the
  # by-slug spelling ahead of this guard as well.
  #
  # The stored value takes effect on the **next container create**, not
  # immediately — same as upstream, which re-reads `App.protected` when it
  # builds the container. A running add-on keeps whatever it started with
  # until the caller restarts it.
  defp handle_addon_security(conn, slug) do
    supervisor_only(conn, fn ->
      cond do
        not App.installed?(slug) ->
          Envelope.send_error(conn, "Addon #{slug} does not exist", 404)

        App.refused?(slug) ->
          send_refused(conn, slug)

        true ->
          case validate_protected_key(conn.body_params) do
            {:ok, action} ->
              apply_protected_action(slug, action)
              Envelope.send_ok(conn, %{})

            {:error, message} ->
              Envelope.send_error(conn, message, 400)
          end
      end
    end)
  end

  # Its process refuses every write, so the setters below would report a
  # save that never happened.
  defp send_refused(conn, slug),
    do: Envelope.send_error(conn, "App #{slug} cannot be loaded; uninstall it", 400)

  # `protected` must be a boolean when present; no key at all is a no-op —
  # upstream's `SCHEMA_SECURITY` marks it optional, so a body carrying only
  # keys Vagus doesn't model must not 400.
  defp validate_protected_key(body) do
    case Map.fetch(body, "protected") do
      :error -> {:ok, :none}
      {:ok, value} when is_boolean(value) -> {:ok, {:set, value}}
      {:ok, _other} -> {:error, "protected must be a boolean"}
    end
  end

  defp apply_protected_action(_slug, :none), do: :ok
  defp apply_protected_action(slug, {:set, value}), do: App.set(slug, protected: value)

  # Deliberately routed through the very same `OptionsSchema.effective/3` call
  # the save path uses (`validate_options_key/2`), so the dry run and the real
  # write can never disagree — a "valid" answer followed by a 400 on save is
  # the one outcome this endpoint exists to prevent.
  defp validate_options_report(%{config: config} = entry, body) do
    options = if is_map(body) and map_size(body) > 0, do: body, else: live_options(entry)

    case OptionsSchema.effective(config.schema, config.options, options) do
      {:ok, _validated} -> %{"valid" => true, "message" => "", "pwned" => false}
      {:error, message} -> %{"valid" => false, "message" => message, "pwned" => false}
    end
  end

  # Validates every known key present in the body *before* applying any of
  # them — a 400 from a bad `watchdog` must not leave a valid `options` half
  # -applied — then applies whichever were present. A body with none of
  # `options`/`watchdog`/`ingress_panel`/`network`/`boot`/`auto_update` (or
  # only genuinely-unmodeled keys like `audio_input`/`audio_output`) is
  # accepted and ignored, matching the pre-existing accept-and-ignore
  # behavior for SCHEMA_OPTIONS keys this emulator doesn't implement.
  #
  # `boot`/`auto_update` (phase 6 chunk A, audit E1/E2) used to fall into
  # that accept-and-ignore bucket themselves: a save 200'd and the value
  # reverted on the next read, because nothing persisted it — the same bug
  # class `network` was previously fixed for, above.
  defp apply_addon_options(conn, slug, config, body) do
    with :ok <- validate_protected_settings(slug, body),
         {:ok, options_action} <- validate_options_key(body, config),
         {:ok, watchdog_action} <- validate_watchdog_key(body),
         {:ok, ingress_panel_action} <- validate_ingress_panel_key(body),
         {:ok, network_action} <- validate_network_key(body, config),
         {:ok, boot_action} <- validate_boot_key(body, config),
         {:ok, auto_update_action} <- validate_auto_update_key(body) do
      apply_options_action(slug, options_action)
      apply_watchdog_action(slug, config, watchdog_action)
      apply_ingress_panel_action(slug, ingress_panel_action)
      apply_network_action(slug, network_action)
      apply_boot_action(slug, boot_action)
      apply_auto_update_action(slug, auto_update_action)
      Envelope.send_ok(conn, %{})
    else
      {:error, message} -> Envelope.send_error(conn, message, 400)
    end
  end

  # Checked here as well as in `App.set/2` so a refused `boot` cannot leave
  # the body's other keys applied.
  defp validate_protected_settings(slug, body) do
    if App.protected?(slug) and (Map.has_key?(body, "boot") or Map.has_key?(body, "watchdog")),
      do: {:error, protected_message(slug)},
      else: :ok
  end

  # `options: nil` resets to no user options; a map is validated (merged over
  # the config defaults, mirroring the start's own write path) —
  # stored raw if valid (not the merged/validated result — each start
  # redoes that merge+validate itself against whatever the config looks like
  # at start time). No `options` key at all is a no-op, not an error.
  defp validate_options_key(body, config) do
    case Map.fetch(body, "options") do
      :error ->
        {:ok, :none}

      {:ok, nil} ->
        {:ok, :reset}

      {:ok, options} when is_map(options) ->
        case OptionsSchema.effective(config.schema, config.options, options) do
          {:ok, _validated} -> {:ok, {:set, options}}
          {:error, _reason} -> {:error, "Invalid options"}
        end

      {:ok, _other} ->
        {:error, "options must be an object or null"}
    end
  end

  defp apply_options_action(_slug, :none), do: :ok
  defp apply_options_action(slug, :reset), do: App.set(slug, options: %{})
  defp apply_options_action(slug, {:set, options}), do: App.set(slug, options: options)

  # The Network card posts `{"network": {"22/tcp": 2222}}` to this same
  # endpoint. Before this it fell into the accept-and-ignore bucket with the
  # unmodeled SCHEMA_OPTIONS keys, so the UI reported a successful save and
  # the port never moved — worse than a 400, which the frontend would at
  # least have surfaced.
  #
  # `null` resets to the config's defaults by dropping the overrides, matching
  # upstream's setter (`self.persist.pop(ATTR_NETWORK)`); a map is narrowed by
  # `Ports.sanitize/2`, which forgets ports the config doesn't declare and
  # rejects a value that isn't a port.
  defp validate_network_key(body, config) do
    case Map.fetch(body, "network") do
      :error ->
        {:ok, :none}

      {:ok, nil} ->
        {:ok, :reset}

      {:ok, posted} when is_map(posted) ->
        with {:ok, p} <- Ports.sanitize(config, posted), do: {:ok, {:set, p}}

      {:ok, _other} ->
        {:error, "network must be an object or null"}
    end
  end

  defp apply_network_action(_slug, :none), do: :ok
  defp apply_network_action(slug, :reset), do: App.set(slug, ports: %{})
  defp apply_network_action(slug, {:set, ports}), do: App.set(slug, ports: ports)

  # `boot` must be `"auto"` or `"manual"` when present (upstream's
  # `SCHEMA_OPTIONS` coerces it to the 2-value `AppBoot` enum — `manual_only`
  # is a config.yaml-only concept, never a valid POST value). An add-on whose
  # CONFIG declares `manual_only` refuses ANY value here — upstream's
  # `AppBootConfigCannotChangeError` — even a `"manual"` that would be a
  # no-op, matching upstream's own unconditional check rather than trying to
  # be more lenient than the real handler. No `boot` key at all is a no-op.
  defp validate_boot_key(body, config) do
    case Map.fetch(body, "boot") do
      :error ->
        {:ok, :none}

      {:ok, _value} when config.boot == "manual_only" ->
        {:error, "App #{config.name} boot option is set to manual_only so it cannot be changed"}

      {:ok, value} when value in ["auto", "manual"] ->
        {:ok, {:set, value}}

      {:ok, _other} ->
        {:error, "boot must be 'auto' or 'manual'"}
    end
  end

  defp apply_boot_action(_slug, :none), do: :ok
  defp apply_boot_action(slug, {:set, value}), do: App.set(slug, boot: value)

  # `auto_update` must be a boolean when present; no key at all is a no-op.
  # Persisted and reported honestly (`Vagus.Addon.Info.render/4`) — Vagus has
  # no periodic auto-updater, so nothing here ever acts on the stored value.
  defp validate_auto_update_key(body) do
    case Map.fetch(body, "auto_update") do
      :error -> {:ok, :none}
      {:ok, value} when is_boolean(value) -> {:ok, {:set, value}}
      {:ok, _other} -> {:error, "auto_update must be a boolean"}
    end
  end

  defp apply_auto_update_action(_slug, :none), do: :ok

  defp apply_auto_update_action(slug, {:set, value}),
    do: App.set(slug, auto_update: value)

  # `watchdog` must be a boolean when present; no key at all is a no-op.
  defp validate_watchdog_key(body) do
    case Map.fetch(body, "watchdog") do
      :error -> {:ok, :none}
      {:ok, value} when is_boolean(value) -> {:ok, {:set, value}}
      {:ok, _other} -> {:error, "watchdog must be a boolean"}
    end
  end

  # `startup: "once"` add-ons silently ignore a `watchdog: true` POST
  # (contract §B8 — the real Supervisor's `App.watchdog` setter logs a
  # warning and drops it rather than persisting a watchdog on a one-shot
  # container) but still return 200, matching the real handler's behavior of
  # never 400ing over this. `false` is always honored (there's nothing
  # unsafe about explicitly disabling a watchdog that could never have been
  # enabled).
  defp apply_watchdog_action(_slug, _config, :none), do: :ok

  defp apply_watchdog_action(slug, %{startup: "once"}, {:set, true}) do
    Logger.warning(
      "Vagus.API.Router: ignoring watchdog=true for #{slug} (startup: once add-ons never watchdog)"
    )

    :ok
  end

  defp apply_watchdog_action(slug, _config, {:set, value}) do
    :ok = App.set(slug, watchdog: value)
  end

  # `ingress_panel` must be a boolean when present; no key at all is a no-op.
  # The Core panel push the real Supervisor also does here
  # (`sys_ingress.update_hass_panel`, contract §B4.4) is applied by
  # `apply_ingress_panel_action/2` below, right after persisting the toggle.
  defp validate_ingress_panel_key(body) do
    case Map.fetch(body, "ingress_panel") do
      :error -> {:ok, :none}
      {:ok, value} when is_boolean(value) -> {:ok, {:set, value}}
      {:ok, _other} -> {:error, "ingress_panel must be a boolean"}
    end
  end

  defp apply_ingress_panel_action(_slug, :none), do: :ok

  defp apply_ingress_panel_action(slug, {:set, value}) do
    :ok = App.set(slug, ingress_panel: value)

    # §B4.4: real Supervisor `await`s `sys_ingress.update_hass_panel(app)`
    # inside this same request. Ours fire-and-forgets (the default async
    # path in `Vagus.Ingress.Panels.update_hass_panel/2`) so this options
    # POST never blocks on Core's availability — see that function's
    # moduledoc for why that's safe (Core re-fetches the full panel list
    # itself rather than trusting the push body).
    Vagus.Ingress.Panels.update_hass_panel(slug)
  end

  # -- backup helpers (M4-P6-T2; §A4) -----------------------------------------

  # Shared supervisor-only-caller guard for the `/core...`/`/homeassistant...`
  # lifecycle routes and the store install/update routes — Core drives its own
  # lifecycle and the addon dashboard from the frontend, an add-on never
  # manages either.
  #
  # Redundant with `Vagus.API.Tiers`' `:supervisor` requirement for the same
  # paths, and deliberately kept: the table is a coarse pre-filter over
  # `path_info`, this is the handler asserting its own contract. Belt and
  # braces is the right posture for the routes that stop and rebuild Core.
  # (The `/backups...` routes no longer use it — see audit A4.)
  defp supervisor_only(conn, fun) do
    if conn.assigns.caller == :supervisor,
      do: fun.(),
      else: refuse(conn, :forbidden)
  end

  # `Vagus.API.Authz` refuses the same callers first and words it from the
  # same place, so which of the two refused does not show.
  defp refuse(conn, kind, subject \\ nil) do
    {status, message} = Refusal.answer(kind, conn.method, subject)
    Envelope.send_error(conn, message, status)
  end

  defp mb(bytes), do: Float.round(bytes / 1_048_576, 2)

  # `GET /backups` / `GET /backups/info` list entry (pinned V1 shape).
  # List/info read the backup's OWN `backup.json` values rather than
  # hardcoding a Vagus-shaped answer (audit C4): an uploaded HAOS full,
  # encrypted backup used to list as an unprotected partial with no Core
  # content — and Core reads `protected` straight out of
  # `location_attributes`, so the frontend offered a passwordless restore of
  # an encrypted tar. Defaults below fire only for keys an old/foreign
  # `backup.json` omits, and default to what Vagus itself always wrote.
  defp backup_list_entry(%{backup: b, size_bytes: size_bytes}) do
    protected = b["protected"] == true

    %{
      slug: b["slug"],
      name: b["name"],
      date: b["date"],
      type: b["type"] || "partial",
      size: mb(size_bytes),
      size_bytes: size_bytes,
      location: nil,
      locations: [nil],
      protected: protected,
      compressed: b["compressed"] != false,
      location_attributes: %{".local" => %{protected: protected, size_bytes: size_bytes}},
      content: %{
        homeassistant: b["homeassistant"] != nil,
        addons: backup_addon_slugs(b),
        folders: b["folders"] || []
      }
    }
  end

  # `backup.json`'s `addons` is caller-controlled on an uploaded tar, so
  # neither of these may assume the wire shape: a non-list, or a list whose
  # elements are strings/numbers, used to raise `FunctionClauseError` /
  # `Protocol.UndefinedError` INSIDE the list handler — and because the boot
  # rescan re-indexes the file, one such upload 500'd `GET /backups` for
  # every caller (Core included) permanently, hiding the very slug needed to
  # DELETE it. Non-map entries are dropped rather than errored: the rest of
  # the listing is still true, and a backup nobody can list is worse than a
  # backup listed with one entry missing.
  defp backup_addon_slugs(b) do
    b |> backup_addon_maps() |> Enum.map(& &1["slug"])
  end

  defp backup_addon_entries(b) do
    b
    |> backup_addon_maps()
    |> Enum.map(fn a ->
      %{slug: a["slug"], name: a["name"], version: a["version"], size: a["size"]}
    end)
  end

  # A **binary `slug`** is required, not just map-ness: `content.addons` is a
  # list of slug strings, and an entry without one would put `nil` in it —
  # breaking any client that expects strings, and meaningless in `info`'s
  # entry list too, since every consumer keys on the slug (Copilot, PR #30).
  defp backup_addon_maps(%{"addons" => addons}) when is_list(addons) do
    Enum.filter(addons, fn
      %{"slug" => slug} -> is_binary(slug)
      _not_a_map_or_no_slug -> false
    end)
  end

  defp backup_addon_maps(_b), do: []

  # `GET /backups/{slug}/info` shape.
  defp backup_info(%{backup: b, size_bytes: size_bytes}) do
    protected = b["protected"] == true

    %{
      slug: b["slug"],
      type: b["type"] || "partial",
      name: b["name"],
      date: b["date"],
      size: mb(size_bytes),
      size_bytes: size_bytes,
      compressed: b["compressed"] != false,
      protected: protected,
      location_attributes: %{".local" => %{protected: protected, size_bytes: size_bytes}},
      supervisor_version: b["supervisor_version"],
      homeassistant: b["homeassistant"],
      location: nil,
      locations: [nil],
      addons: backup_addon_entries(b),
      repositories: b["repositories"] || [],
      folders: b["folders"] || [],
      homeassistant_exclude_database: nil,
      extra: b["extra"] || %{}
    }
  end

  # Real jobs (audit B1/C1's first half): Core kicks off a backup and then
  # polls `GET /jobs/{uuid}` with the returned id, so the id must resolve and
  # the job must eventually read `done`. Stage granularity here is coarse
  # (created → done) — phase 4 owns routing the backup internals through the
  # job. `background: true` runs the tar in a supervised task; the sync path
  # keeps returning `slug` alongside `job_id`.
  # Upstream's create schema is PREVENT_EXTRA: a genuinely unknown body key
  # is a 400, not silently dropped (audit C5). The keys upstream declares
  # but Vagus doesn't implement (`compressed`, `location`,
  # `homeassistant_exclude_database`) stay accepted-and-ignored — that is
  # upstream's own accepted vocabulary, and refusing it would break callers
  # upstream tolerates.
  @backup_new_keys ~w(addons background compressed extra filename folders
                      homeassistant homeassistant_exclude_database location
                      name password)

  # Upstream's restore schema, same PREVENT_EXTRA discipline. Declared here
  # (not next to its handler) because module attributes must precede their
  # first use in source order.
  @backup_restore_keys ~w(addons background folders homeassistant location password)

  defp handle_backup_new_partial(conn, params) do
    with :ok <- reject_unknown_keys(params, @backup_new_keys),
         :ok <- reject_password(params),
         :ok <- reject_homeassistant(params, "Core backup not supported"),
         :ok <- reject_folders(params),
         :ok <- validate_filename(params),
         {:ok, extra} <- validate_extra(params),
         {:ok, addon_slugs} <- resolve_create_addon_slugs(params) do
      job = Jobs.create("backup_manager_partial_backup", nil, server: jobs_server())

      create = fn ->
        Backups.create_partial(Map.get(params, "name"), addon_slugs, extra: extra)
      end

      if background?(conn) do
        result =
          start_job_task(job, fn ->
            finish_backup_new_job(job, create.())
          end)

        send_job_task_result(conn, job, result)
      else
        result = run_with_job(job, create)

        finish_backup_new_job(job, result)

        case result do
          {:ok, slug} ->
            Envelope.send_ok(conn, %{slug: slug, job_id: job})

          {:error, reason} ->
            Envelope.send_error(conn, backup_new_error_message(reason), 400)
        end
      end
    else
      {:error, message} -> Envelope.send_error(conn, message, 400)
    end
  end

  # The finished backup's slug lands in the job's `reference` — that is where
  # Core's backup flow reads it from when it ran with `background: true`.
  defp finish_backup_new_job(job, {:ok, slug}) do
    Jobs.update(job, [reference: slug], jobs_server())
    Jobs.finish(job, [], jobs_server())
  end

  defp finish_backup_new_job(job, {:error, reason}) do
    Jobs.finish(
      job,
      [errors: [Jobs.error_entry("BackupError", backup_new_error_message(reason))]],
      jobs_server()
    )
  end

  defp backup_new_error_message({:not_installed, addon_slug}),
    do: "Addon #{addon_slug} is not installed"

  defp backup_new_error_message({:busy, addon_slug}), do: busy_message(addon_slug)

  defp backup_new_error_message({:backup_failed, addon_slug, :shutting_down}),
    do: "Backup of addon #{addon_slug} was interrupted: the system is shutting down"

  defp backup_new_error_message({:staging, reason}),
    do: "Backup could not be staged: #{inspect(reason)}"

  defp backup_new_error_message({:backup_failed, addon_slug, reason}),
    do: "Backup of addon #{addon_slug} failed: #{inspect(reason)}"

  defp backup_new_error_message(reason), do: inspect(reason)

  defp handle_backup_restore(conn, slug, params) do
    case Backups.get(slug) do
      :error ->
        Envelope.send_error(conn, "Backup does not exist", 404)

      {:ok, _entry} ->
        with :ok <- reject_unknown_keys(params, @backup_restore_keys),
             :ok <- reject_password(params),
             :ok <- reject_homeassistant(params, "Core restore not supported"),
             :ok <- reject_folders(params),
             {:ok, addon_slugs} <- require_addons_list(params),
             :ok <- reject_protected_restore(addon_slugs) do
          run_backup_restore(conn, slug, addon_slugs)
        else
          {:error, message} -> Envelope.send_error(conn, message, 400)
        end
    end
  end

  # Restore runs per slug in order, so a protected slug late in the list would
  # be refused only after the earlier ones were already overwritten.
  defp reject_protected_restore(addon_slugs) do
    cond do
      AdminPanel.slug() in addon_slugs -> {:error, restore_system_app_message()}
      Enum.any?(addon_slugs, &App.orchestrator?/1) -> {:error, @restore_protected_message}
      true -> :ok
    end
  end

  defp run_backup_restore(conn, slug, addon_slugs) do
    job = Jobs.create("backup_manager_partial_restore", slug, server: jobs_server())

    if background?(conn) do
      result =
        start_job_task(job, fn ->
          finish_restore_job(job, Backups.restore_partial(slug, addon_slugs))
        end)

      send_job_task_result(conn, job, result)
    else
      result = run_with_job(job, fn -> Backups.restore_partial(slug, addon_slugs) end)
      finish_restore_job(job, result)

      case result do
        :ok ->
          Envelope.send_ok(conn, %{job_id: job})

        {:error, reason} ->
          Envelope.send_error(conn, restore_error_message(reason), 400)
      end
    end
  end

  defp finish_restore_job(job, :ok), do: Jobs.finish(job, [], jobs_server())

  defp finish_restore_job(job, {:error, reason}) do
    Jobs.finish(
      job,
      [errors: [Jobs.error_entry("BackupError", restore_error_message(reason))]],
      jobs_server()
    )
  end

  defp restore_error_message(message) when is_binary(message), do: message
  defp restore_error_message({:restore, addon_slug, :busy}), do: busy_message(addon_slug)

  defp restore_error_message({:restore, _addon_slug, :protected}),
    do: @restore_protected_message

  defp restore_error_message({:restore, _addon_slug, :system_app}),
    do: restore_system_app_message()

  defp restore_error_message({:restore, addon_slug, :shutting_down}),
    do: "Restore of addon #{addon_slug} was interrupted: the system is shutting down"

  defp restore_error_message({:restore, addon_slug, :backup_changed}),
    do: "Restore of addon #{addon_slug} stopped: the backup changed after it was checked"

  defp restore_error_message({:restore, addon_slug, {:staging, reason}}),
    do: "Restore of addon #{addon_slug} could not stage its data: #{inspect(reason)}"

  defp restore_error_message({:restore, addon_slug, {:remove_data_dir, reason}}),
    do: "Restore of addon #{addon_slug} could not clear its data: #{inspect(reason)}"

  defp restore_error_message({:restore, addon_slug, reason}),
    do: "Restore of addon #{addon_slug} failed: #{inspect(reason)}"

  defp restore_error_message(reason), do: inspect(reason)

  # path is internal/config-derived, not request input
  # sobelow_skip ["Traversal.FileModule", "Traversal.SendFile"]
  defp handle_backup_download(conn, slug) do
    case Backups.get(slug) do
      {:ok, %{backup: b, path: path}} ->
        filename = Regex.replace(~r/[^A-Za-z0-9]+/, b["name"] || slug, "_") <> ".tar"

        conn
        |> put_resp_content_type("application/tar", nil)
        |> put_resp_header("content-disposition", "attachment; filename=#{filename}")
        |> send_file(200, path)

      :error ->
        Envelope.send_error(conn, "Backup does not exist", 404)
    end
  end

  # Memoized `Plug.Parsers.init/1` result for the route-local multipart parse
  # below — `init/1` only normalizes options into an opaque tuple, so
  # computing it once at compile time (rather than per-request) is safe.
  # 2GB, up from 256MB (audit C6's cap revisit). The limit never protected
  # RAM — `Plug.Parsers.MULTIPART` spools the part to a `Plug.Upload` temp
  # FILE in 1MB reads and the handler above never loads it — so what it
  # bounds is the spool filesystem.
  #
  # **Which is only true because that filesystem is now the data partition.**
  # `/tmp` on both boards is a tmpfs sized at 10% of RAM (measured
  # 2026-07-30: **96MB** on the rpi3), so with Plug's default spool location
  # this cap WAS a RAM bound and an upload died around 96MB — below even the
  # old 256MB limit. `config/target.exs` sets `PLUG_TMPDIR=/root/tmp` via
  # erlinit, putting the spool on ext4 (28.8G, 17.5G free on the rpi3);
  # 2GB then leaves room for the `File.cp/2` copy of the same tar beside it.
  #
  # Since plug 1.21 the two bounds are split: `:file_length` caps the parts
  # spooled to `Plug.Upload` files (the tar, 2GB as above) and `:length`
  # caps only the parts kept in memory. The handler reads nothing but the
  # upload, so in-memory form fields get a 1MB cap rather than 2GB of RAM.
  @multipart_parser_opts Plug.Parsers.init(
                           parsers: [
                             {:multipart, length: 1_000_000, file_length: 2_147_483_648}
                           ],
                           pass: []
                         )

  # The uploaded tar is validated by `Backups.put_path/1` itself
  # (`Vagus.Backup.read_file/1`) — any field name is accepted (the first
  # `%Plug.Upload{}` found in the parsed multipart params is used), matching
  # the real Supervisor's tolerance of arbitrary multipart field naming.
  #
  # Multipart parsing happens HERE (B1), not on the router-wide
  # `Plug.Parsers` — by the time this runs, `Vagus.API.Auth` has authenticated
  # the caller AND graded it against `Vagus.API.Tiers`, so the
  # 256MB/disk-spooling multipart parse only ever happens for a caller that
  # cleared the `/backups.*` requirement. The body is still unread at this
  # point (the router-wide parser passed it through, `pass: ["*/*"]`), so
  # `parse_multipart/1` is reading it for the first time.
  #
  # That requirement is `:backup`, NOT supervisor-only — it was the latter
  # until the 2026-07-29 audit's A4, and an earlier version of this comment
  # still claimed `supervisor_only/2` gated the route. It does not: a
  # `hassio_role: backup` add-on reaches here, which is upstream's own tier and
  # deliberate.
  #
  # Nothing bounds concurrent uploads. A single-slot gate was tried and
  # reverted (review round 2): holding a slot across a body read whose
  # `read_timeout` resets per byte let one slow caller wedge every upload
  # including Core's own — an unbounded availability risk in place of a
  # bounded disk one — and it covered only this route while
  # `/backups/new/partial`, `/restore/partial` and `/download` each hold a
  # whole tar in caller memory too. Bounding this family is phase 4's job,
  # alongside the 512/256MB caps it already owns; a gate on one of the four
  # routes is not a bound, it just reads like one.
  # path is internal/config-derived, not request input
  # sobelow_skip ["Traversal.FileModule"]
  defp handle_backup_upload(conn) do
    case parse_multipart(conn) do
      {:ok, conn} ->
        case first_upload(conn.body_params) do
          {:ok, %Plug.Upload{path: path}} ->
            # `put_path/1`, never `File.read` into memory (audit C6): the
            # multipart part is already spooled to disk by `Plug.Upload`, so
            # only `backup.json` is parsed and the tar is `cp`'d — a real
            # HAOS-sized backup no longer costs 2-3× its size in RAM.
            case Backups.put_path(path) do
              {:ok, slug} -> Envelope.send_ok(conn, %{slug: slug})
              _error -> Envelope.send_error(conn, "invalid backup file", 400)
            end

          :error ->
            Envelope.send_error(conn, "no file uploaded", 400)
        end

      {:error, conn} ->
        Envelope.send_error(conn, "invalid backup upload", 400)
    end
  end

  # `pass: []` on this route-local parser means a non-multipart content-type
  # raises `Plug.Parsers.UnsupportedMediaTypeError` (this route has no other
  # valid upload method) rather than silently passing through unparsed; a
  # malformed multipart body raises `Plug.Parsers.ParseError`. Both are
  # honest 400s here rather than falling through to the router's generic
  # `Plug.ErrorHandler`/`handle_errors/2`, which would 415/500 them.
  defp parse_multipart(conn) do
    {:ok, Plug.Parsers.call(conn, @multipart_parser_opts)}
  rescue
    e in [Plug.Parsers.ParseError, Plug.Parsers.UnsupportedMediaTypeError] ->
      Logger.debug("Vagus.API.Router: multipart upload parse failed: #{Exception.message(e)}")
      {:error, conn}
  end

  defp first_upload(params) when is_map(params) do
    case Enum.find_value(params, fn {_k, v} -> match?(%Plug.Upload{}, v) and v end) do
      %Plug.Upload{} = upload -> {:ok, upload}
      _ -> :error
    end
  end

  defp first_upload(_params), do: :error

  # The C5 unknown-key 400 (upstream schemas default to PREVENT_EXTRA, so a
  # typo'd key errors there rather than silently doing nothing).
  defp reject_unknown_keys(params, allowed) do
    case Map.keys(params) -- allowed do
      [] -> :ok
      unknown -> {:error, "unknown keys: #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  # `vol.Optional(ATTR_EXTRA): dict` — absent is fine, a non-map is a 400.
  defp validate_extra(params) do
    case Map.get(params, "extra") do
      nil -> {:ok, nil}
      extra when is_map(extra) -> {:ok, extra}
      _other -> {:error, "extra must be a dict"}
    end
  end

  defp reject_password(params) do
    case Map.get(params, "password") do
      v when is_binary(v) and v != "" -> {:error, "protected backups are not supported"}
      _ -> :ok
    end
  end

  defp reject_homeassistant(params, message) do
    if Map.get(params, "homeassistant") == true, do: {:error, message}, else: :ok
  end

  defp reject_folders(params) do
    case Map.get(params, "folders") do
      list when is_list(list) and list != [] -> {:error, "folder backup not supported"}
      _ -> :ok
    end
  end

  defp validate_filename(params) do
    case Map.get(params, "filename") do
      nil ->
        :ok

      fname when is_binary(fname) ->
        if Regex.match?(~r/^[^\/]+\.tar$/, fname),
          do: :ok,
          else: {:error, "filename must match ^[^/]+\\.tar$"}

      _other ->
        {:error, "filename must be a string"}
    end
  end

  # `"ALL"` resolves to every currently-installed slug (§A4's
  # `addons:"ALL"|[slug]`); an explicit list is passed through as-is (whether
  # each slug is actually installed is `Backups.create_partial/3`'s concern).
  defp resolve_create_addon_slugs(params) do
    case Map.get(params, "addons") do
      "ALL" ->
        {:ok, App.slugs()}

      list when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: {:ok, list},
          else: {:error, "addons must be a list of slugs"}

      _other ->
        {:error, "addons is required (\"ALL\" or a list of slugs)"}
    end
  end

  # Partial restore's `addons` is always an explicit list (no `"ALL"`, §A4).
  defp require_addons_list(params) do
    case Map.get(params, "addons") do
      list when is_list(list) ->
        if Enum.all?(list, &is_binary/1),
          do: {:ok, list},
          else: {:error, "addons must be a list of slugs"}

      _other ->
        {:error, "addons is required and must be a list of slugs"}
    end
  end

  # -- jobs helpers ----------------------------------------------------------

  # Injectable like `core_lifecycle/0` above, so mutating router tests can
  # point at an isolated registry instead of dirtying the global one.
  defp jobs_server, do: Application.get_env(:vagus, :jobs_server, Jobs)

  # Background job work runs under `Vagus.Jobs.TaskSupervisor` — never linked
  # to the request process, which has already answered `{job_id}` and gone
  # away. The supervisor's `max_children` (see `Vagus.Application`) is the
  # concurrency bound; at the cap the job is finished with an honest error
  # and the caller told to retry, rather than quietly queueing tar-holding
  # work the board has no memory for.
  defp start_job_task(job, fun) do
    case Task.Supervisor.start_child(Vagus.Jobs.TaskSupervisor, fn -> run_with_job(job, fun) end) do
      {:ok, _pid} ->
        :ok

      {:error, :max_children} ->
        Jobs.finish(
          job,
          [errors: [Jobs.error_entry("JobStartError", "too many background jobs running")]],
          jobs_server()
        )

        {:error, :max_children}

      # Any other refusal (e.g. the supervisor mid-restart under its own
      # budget): same discipline — the job must not be left un-`done` for
      # Core to poll forever (Copilot, PR #29). Detail to the log, generic
      # entry on the wire.
      {:error, reason} ->
        Logger.error("Vagus.API.Router: could not start job #{job}: #{inspect(reason)}")

        Jobs.finish(
          job,
          [errors: [Jobs.error_entry("JobStartError", "failed to start the background job")]],
          jobs_server()
        )

        {:error, :start_failed}
    end
  end

  # Shared crash guard for BOTH the sync and background paths (review W2): a
  # producer that raises/exits/throws must still leave its job `done` with an
  # honest error — Core would otherwise poll it forever, since eviction only
  # reaps done trees. `catch kind, reason` rather than `rescue` because a
  # `GenServer.call` timeout is an exit, not an exception. The detail is
  # logged, never stored in the job: exception payloads (`MatchError`,
  # `KeyError`) can embed resolved add-on options, and job errors are
  # readable at `:default` tier via `/jobs/info` (review W3).
  defp run_with_job(job, fun) do
    fun.()
  catch
    kind, reason ->
      Logger.error(
        "Vagus.API.Router: job #{job} crashed: " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )

      Jobs.finish(
        job,
        [errors: [Jobs.error_entry("UnexpectedError", "the operation crashed; see the log")]],
        jobs_server()
      )

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp send_job_task_result(conn, job, :ok), do: Envelope.send_ok(conn, %{job_id: job})

  defp send_job_task_result(conn, _job, {:error, :max_children}) do
    Envelope.send_error(conn, "too many background jobs running; retry later", 429)
  end

  defp send_job_task_result(conn, _job, {:error, :start_failed}) do
    Envelope.send_error(conn, "failed to start the background job; retry later", 500)
  end

  # -- discovery helpers -----------------------------------------------------

  # The V1 single/list message shape Core's hassio discovery reads.
  defp discovery_view(%{uuid: uuid, addon: addon, service: service, config: config}) do
    %{addon: addon, service: service, uuid: uuid, config: config}
  end

  # POST /discovery body `SCHEMA_DISCOVERY`: {service(req str), config(req dict)}.
  defp validate_discovery(params) when is_map(params) do
    with {:ok, service} <- require_string(params, "service"),
         config when is_map(config) <- Map.get(params, "config") do
      {:ok, service, config}
    else
      _ -> {:error, "config is required and must be an object"}
    end
  end

  defp validate_discovery(_params), do: {:error, "invalid discovery body"}

  # Resolve the slug an info request may read: the supervisor (Core) may read
  # any slug; an add-on may read `self` or its own slug, nothing else. The
  # supervisor slug comes from the URL, so validate it before it's interpolated
  # into a container ref (`addon_<slug>`) or the `options.json` path — a `/` or
  # `..` must never shape a Docker ref or traverse the data root.
  #
  # The app half is `Vagus.API.Tiers`' `subject: :self` on the info, stats
  # and logs rows, which refuses first. The slug check is only here.
  defp resolve_info_slug(slug, :supervisor) do
    if valid_slug?(slug), do: {:ok, slug}, else: {:error, :forbidden}
  end

  defp resolve_info_slug(slug, {:addon, %{slug: own}} = caller) do
    if Policy.own_slug?(caller, slug), do: {:ok, own}, else: {:error, :forbidden}
  end

  defp resolve_info_slug(_slug, _caller), do: {:error, :forbidden}

  # Add-on slugs are `RE_SLUG` (`[A-Za-z0-9._-]`); additionally forbid `..` so
  # the value is safe both as a Docker ref suffix and a path component.
  defp valid_slug?(slug) do
    Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, slug) and not String.contains?(slug, "..")
  end

  # -- auth helpers ----------------------------------------------------------

  defp handle_auth(conn) do
    caller = conn.assigns.caller

    with true <- Policy.may_authenticate?(caller),
         {:addon, %{slug: slug}} <- caller do
      case extract_credentials(conn) do
        {:ok, username, password} ->
          if Vagus.Auth.check_login(username, password, slug) do
            Envelope.send_ok(conn, %{})
          else
            unauthorized_basic(conn)
          end

        :error ->
          unauthorized_basic(conn)
      end
    else
      _ -> refuse(conn, :no_auth_api)
    end
  end

  # Credential channels in order: Basic header, then JSON/form body
  # (`username` or its alias `user`, plus `password`).
  defp extract_credentials(conn) do
    case basic_credentials(conn) do
      {:ok, _username, _password} = ok ->
        ok

      :error ->
        params = conn.body_params
        username = params["username"] || params["user"]
        password = params["password"]

        if is_binary(username) and is_binary(password),
          do: {:ok, username, password},
          else: :error
    end
  end

  defp basic_credentials(conn) do
    with ["Basic " <> encoded] <- get_req_header(conn, "authorization"),
         {:ok, decoded} <- Base.decode64(encoded),
         [username, password] <- String.split(decoded, ":", parts: 2) do
      {:ok, username, password}
    else
      _ -> :error
    end
  end

  defp unauthorized_basic(conn) do
    conn
    |> put_resp_header("www-authenticate", ~s(Basic realm="Home Assistant Authentication"))
    |> Envelope.send_error("Invalid authentication", 401)
  end

  # -- caller/grant helpers (see Vagus.API.Auth for how :caller is assigned) --

  defp addon_slug({:addon, %{slug: slug}}), do: slug
  defp addon_slug(_), do: nil

  # Discovery reads are Core-only (`@require_home_assistant`): Core polls with
  # the supervisor token, resolved to `:supervisor` by `Vagus.API.Auth`.
  defp home_assistant?(:supervisor), do: true
  defp home_assistant?(_caller), do: false

  # Validate a service publish body. Only `mqtt` is known (§A3.1
  # SCHEMA_SERVICE_MQTT).
  defp validate_service("mqtt", params) when is_map(params) do
    with {:ok, host} <- require_string(params, "host"),
         {:ok, port} <- require_port(params, "port"),
         {:ok, protocol} <- mqtt_protocol(params) do
      data =
        %{
          "host" => host,
          "port" => port,
          "ssl" => Map.get(params, "ssl", false),
          "protocol" => protocol
        }
        |> put_optional_string(params, "username")
        |> put_optional_string(params, "password")

      if is_boolean(data["ssl"]), do: {:ok, data}, else: {:error, "ssl must be a boolean"}
    end
  end

  defp validate_service(service, _params), do: {:error, "unknown service '#{service}'"}

  defp require_string(params, key) do
    case Map.get(params, key) do
      v when is_binary(v) -> {:ok, v}
      _ -> {:error, "#{key} is required"}
    end
  end

  defp require_port(params, key) do
    case Map.get(params, key) do
      p when is_integer(p) and p >= 1 and p <= 65_535 -> {:ok, p}
      _ -> {:error, "#{key} must be a port (1-65535)"}
    end
  end

  defp mqtt_protocol(params) do
    case Map.get(params, "protocol", "3.1.1") do
      v when v in ["3.1", "3.1.1"] -> {:ok, v}
      _ -> {:error, "protocol must be 3.1 or 3.1.1"}
    end
  end

  defp put_optional_string(data, params, key) do
    case Map.get(params, key) do
      v when is_binary(v) -> Map.put(data, key, v)
      _ -> data
    end
  end
end
