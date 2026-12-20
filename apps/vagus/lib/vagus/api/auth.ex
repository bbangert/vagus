defmodule Vagus.API.Auth do
  @moduledoc """
  Token auth + caller resolution for the Supervisor-API emulator.

  Every request must carry a token — either `Authorization: Bearer <token>` or
  `X-Supervisor-Token: <token>` (bashio/add-ons use the latter) — with two
  exceptions: the icon/logo GETs Core's proxy forwards with no `Authorization`
  header at all, and `GET /supervisor/ping` (upstream's `no_security_check`
  lists it literally — `security.py`'s `_V1_PATTERNS.no_security_check`
  alternation — so it is answered before token validation and
  `request[REQUEST_FROM]` is left `None`). Both carve-outs are recognised by
  this module itself via `unauthenticated?/1`.

  That decision is deliberately made HERE and nowhere else. An earlier
  revision had the router set a `conn.assigns[:auth_bypass]` flag that this
  module honored; assigns are a channel any plug can write, so trusting one
  at the auth boundary meant a future plug could disable authentication for
  any route by accident. There is now no flag to set.

  A token-free request must also be admitted by `Vagus.API.Authz` as
  `:anonymous`. The table's rows carry no method, so it cannot decide this
  alone; requiring both means neither can open a path by itself.

  Before any of that, `call/2` checks upstream's `BLACKLIST` — every caller,
  Core included, refused with 403 on `/core/api/hassio/…` and
  `/homeassistant/api/hassio/…` regardless of token or role. See
  `Vagus.API.Tiers.blacklisted?/1`'s doc for why this predates token
  resolution and is not expressed as a tier requirement.

  The token is resolved to a **caller**, assigned on `conn.assigns.caller`, so
  add-on-facing endpoints can authorize:

    * the token `Vagus.API.Token` resolves (constant-time
      `Plug.Crypto.secure_compare/2`, checked first so Core's polling never
      touches the registry) → `:supervisor`;
    * a running app's per-start token, found by its hash in
      `Vagus.App.Directory` and answered by its process → `{:addon, identity}`;
    * otherwise a 401 error envelope, halted before dispatch.

  A request on Core's unix socket carries no token and is `:supervisor` by
  where it arrived (`Vagus.API.CoreSocket.principal/1`), as upstream names a
  socket's requests after the socket.

  ## The role gate

  An authenticated caller is then graded by `Vagus.API.Authz` against
  `Vagus.API.Tiers`: its tier is assigned on `conn.assigns.tier`, and a path
  demanding more than the caller holds is refused with 403 (upstream raises
  `HTTPForbidden`) before `:match` ever runs. This module never compares a
  tier with a requirement itself.

  `conn.path_info` is not percent-decoded and `:match` decodes it, so the
  evaluator is given both spellings and holds the caller to the stricter.

  That check lives here rather than in a second router plug for the same
  reason the icon/logo carve-out does. This module is the authorisation
  boundary; splitting reachability across two plugs means two places to get it
  wrong, and the audit that produced this gate found exactly that failure —
  `supervisor_only/2` was applied by hand and 26 routes never got it. The
  *table* is separate and diffable (`Vagus.API.Tiers`); applying it is not.

  `conn.assigns.caller` is unchanged. Every handler guard is still there, now
  behind the gate: the per-caller grants a handler used to decide alone
  (`auth_api`, `services_role`, an app's own slug) are predicates on the
  table's rows, refused here first and worded by `Vagus.API.Refusal` as the
  handler words it. What a predicate cannot read (a discovery message's
  owner, the service a body names, provide against read) remains the
  handler's alone.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Vagus.API.{Authz, CoreSocket, Envelope, Refusal, SourceGuard, Tiers, Token}
  alias Vagus.App

  @impl Plug
  def init(opts), do: opts

  # Kinds served without a token. See `unauthenticated?/1`.
  @unauthenticated_asset_kinds ~w(icon logo)

  @impl Plug
  def call(conn, opts)

  def call(%Plug.Conn{} = conn, _opts) do
    anonymous = Authz.authorize(:anonymous, action(conn), ctx(conn))

    cond do
      anonymous == {:error, :blacklisted} -> refuse_blacklisted(conn)
      anonymous == :ok and unauthenticated?(conn) -> conn
      true -> authenticate(conn)
    end
  end

  defp action(conn), do: {:rest, :supervisor_api, conn.method, conn.path_info}

  # `URI.decode/1` per segment is exactly what `Plug.Router` matches on. It
  # never fails: an invalid escape stays as written, here and there.
  defp ctx(conn),
    do: %{leg: :supervisor_api, decoded_segments: Enum.map(conn.path_info, &URI.decode/1)}

  @doc """
  Whether `conn` is one of the two GETs that must be served with no token at
  all: an add-on's icon/logo, or `/supervisor/ping`.

  Computed here rather than read from an assign set by an earlier plug. An
  assign is a channel any plug in the pipeline could write, so trusting one
  at the auth boundary would mean a future plug could disable authentication
  for *any* route by accident. Nothing outside this module decides that a
  request skips auth.

  The icon/logo exemption is forced, not chosen: Core's proxy forwards these
  GETs with no `Authorization` header at all
  (`homeassistant/components/hassio/http.py` — when `PATHS_NO_AUTH` matches,
  the branch short-circuits before the header is set, for admins too), and
  Supervisor skips its own middleware for them (`no_security_check` splices
  in `_V1_FRONTEND_PATHS`, i.e. `|/(store/)?addons/<RE_SLUG>/(logo|icon)`).
  Requiring a token here means permanently broken images, whatever the
  frontend does.

  `/supervisor/ping` is exempted for the same upstream reason, via a
  different member of the same set: it is listed literally in
  `no_security_check` (`security.py` L172,
  `_V1_PATTERNS.no_security_check`'s alternation), so upstream answers it
  before `token_validation` runs at all and leaves `request[REQUEST_FROM]`
  as `None`. Audit B1: Vagus previously routed this through the normal
  token gate and 401ed a caller pinging before it holds one — a health-check
  probe, a supervised-installer script, or `bashio::supervisor.ping` from an
  add-on with `hassio_api: false`, all of which the real Supervisor answers
  200. Because this short-circuits *before* token handling, exactly like
  upstream, a ping that DOES carry a token is not graded either — no tier
  check runs for it, matching `request[REQUEST_FROM] = None` rather than
  resolving a caller. This does not widen LAN exposure: `Vagus.API.SourceGuard`
  still fronts every route ahead of this plug, ping included.

  Deliberately narrow: GET only, exact `path_info` match (never a regex over
  the raw path), and for the asset case a slug that passes
  `Vagus.Addon.Config.valid_slug?/1`. Core itself 405s a non-GET on either
  family of paths, so the method restriction matches upstream rather than
  merely being cautious.
  """
  @spec unauthenticated?(Plug.Conn.t()) :: boolean()
  def unauthenticated?(%Plug.Conn{method: "GET", path_info: ["supervisor", "ping"]}), do: true

  def unauthenticated?(%Plug.Conn{method: "GET", path_info: path_info}),
    do: asset_path?(path_info)

  def unauthenticated?(%Plug.Conn{}), do: false

  defp asset_path?(["addons", slug, kind]), do: asset?(kind, slug)
  defp asset_path?(["store", "addons", slug, kind]), do: asset?(kind, slug)
  defp asset_path?(_path_info), do: false

  defp asset?(kind, slug),
    do: kind in @unauthenticated_asset_kinds and Vagus.Addon.Config.valid_slug?(slug)

  # Upstream logs `_LOGGER.error("%s is blacklisted!", request.path)` per
  # request. Vagus does NOT, and the path is only half the reason.
  #
  # Omitting the path is obvious: an attacker-controlled byte string in a
  # pre-auth log line is the RingLogger-flush primitive phase 7 named
  # (security-phase7.md H1). But a *static* message per request is still one
  # ring slot per request from a caller that needs no credential and can
  # repeat at will — the volume is the primitive, not just the content, and
  # this shipped as `Logger.error` until review caught it (PR #34). Upstream
  # can afford per-request logging because it logs to a container's rotated
  # journald; RingLogger is fixed-size and is the only forensic record on a
  # Nerves device.
  #
  # So this counts, exactly as `Vagus.API.Dispatcher`'s `report_filtered/2`
  # does for the exploit filter, sharing that one counter and its single
  # per-tick summary line. The label is a compile-time constant naming the
  # family — never `conn.path_info` — so no sanitizer is needed and none is
  # borrowed from `Dispatcher` (its own is private and reused nowhere else).
  #
  # The `enabled?/0` split matches `report_filtered/2`'s and is deliberate:
  # on device the counter is running and the ring is worth protecting; on
  # `:host`/`:test` the counter process does not exist (`start_link/1` returns
  # `:ignore`) and there is no ring to flush, so a developer gets the line.
  @blacklist_label "api/hassio proxy path"

  defp refuse_blacklisted(conn) do
    if SourceGuard.enabled?() do
      SourceGuard.record_filtered(:blacklist, @blacklist_label)
    else
      Logger.warning("Vagus.API.Auth: refused a blacklisted #{@blacklist_label}")
    end

    Envelope.send_error(conn, "unauthorized", 403)
  end

  # Upstream names a request on a principal's unix socket after the socket
  # and never looks at a token there (`security.py`'s `token_validation`).
  defp authenticate(conn) do
    case CoreSocket.principal(conn) || conn |> token() |> principal() do
      :anonymous -> unauthorized(conn)
      caller -> authorize(conn, caller)
    end
  end

  @doc """
  Who a token belongs to. `nil` is no token, and a token nobody holds is
  nobody's: both are `:anonymous`.

  The Core proxy names its caller with this too, so the two legs cannot come
  to disagree about whose token is whose.
  """
  @spec principal(String.t() | nil) :: Authz.principal()
  def principal(nil), do: :anonymous

  def principal(token) when is_binary(token) do
    if Plug.Crypto.secure_compare(token, Token.get()) do
      :supervisor
    else
      case App.identity_for_token(token) do
        {:ok, identity} -> {:addon, identity}
        :error -> :anonymous
      end
    end
  end

  defp token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] ->
        token

      _other ->
        case get_req_header(conn, "x-supervisor-token") do
          [token | _] -> token
          [] -> nil
        end
    end
  end

  # Grade the caller, record both halves on the conn, and refuse a path it
  # cannot reach. `:tier` is assigned even on the refusal path so a handler or
  # a test observing a halted conn sees why.
  defp authorize(conn, caller) do
    tier = Tiers.caller_tier(caller)

    conn =
      conn
      |> assign(:caller, caller)
      |> assign(:tier, tier)

    action = action(conn)
    ctx = ctx(conn)

    case Authz.authorize(caller, action, ctx) do
      :ok ->
        conn

      # A tier refusal is 403, matching upstream's `HTTPForbidden` for a
      # token that resolves but has no role for the path (`security.py`'s
      # final `raise`), and the router's own wrong-caller shape
      # (`supervisor_only/2`). A predicate's is whatever its row says.
      {:error, :forbidden} ->
        count_refusal(Authz.refusal_label(action, ctx))
        {status, message} = Authz.answer(caller, action, ctx)
        Envelope.send_error(conn, message, status)

      # Anything else still refuses, so a result this plug has no branch for
      # can never fall through to the handler.
      _refused ->
        count_refusal(Authz.refusal_label(action, ctx))
        {status, message} = Refusal.answer(:forbidden, conn.method, nil)
        Envelope.send_error(conn, message, status)
    end
  end

  # Counted like a blacklist refusal, for the same reason: an installed app
  # can repeat a refused request at will. `label` names what the path demands
  # and carries none of the request.
  defp count_refusal(label) do
    if SourceGuard.enabled?() do
      SourceGuard.record_filtered(:authz, label)
    else
      Logger.warning("Vagus.API.Auth: refused a request (#{label})")
    end
  end

  defp unauthorized(conn), do: Envelope.send_error(conn, "unauthorized", 401)
end
