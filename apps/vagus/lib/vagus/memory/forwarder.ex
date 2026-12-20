defmodule Vagus.Memory.Forwarder do
  @moduledoc """
  The board's memory MCP endpoint, `/mcp`, as a reverse proxy to the memory
  hub (`Vagus.Memory.hub/0`), which holds the tools, the store and the MCP
  sessions for every board. This side keeps the boundary (peer, Origin, body
  cap) and stamps the caller's identity: `X-Vagus-Board` is always this
  board's (`Vagus.Board.id/0`), `X-Vagus-Task` the client's own if it is a
  sane one, else `?task=`, else `peer:<address>`.

  The response is streamed, since the hub answers in SSE. There is no local
  fallback: a failure is a 503 or 502 with a JSON-RPC error body.
  """

  @behaviour Plug

  import Plug.Conn

  alias Vagus.Memory

  require Logger

  @body_cap 1_048_576
  @read_ms 15_000
  # Far above the hub's own tool budget, so it only cuts off a hung hub.
  @receive_timeout 30_000
  @request_headers ~w(content-type accept mcp-session-id mcp-protocol-version last-event-id)
  @response_headers ~w(content-type mcp-session-id cache-control)
  # On every upstream request. A hub URL whose host name resolves to this
  # listener passes `Memory.hub/0`'s literal-address check; the second hop
  # carries this and is refused, where it would otherwise loop until the
  # pool is exhausted. Never in `@request_headers`: a client's own is the
  # loop signal, not something to pass on.
  @marker "x-vagus-forwarded"

  @impl Plug
  def init(opts) do
    %{
      finch: Keyword.get(opts, :finch, Vagus.Memory.Finch),
      hub: Keyword.get(opts, :hub, &Memory.hub/0),
      board: Keyword.get(opts, :board, &Vagus.Board.id/0),
      receive_timeout: Keyword.get(opts, :receive_timeout, @receive_timeout)
    }
  end

  @impl Plug
  def call(%Plug.Conn{path_info: ["mcp"]} = conn, opts) do
    cond do
      not local_peer?(conn.remote_ip) -> send_resp(conn, 403, "")
      not local_origin?(conn) -> send_resp(conn, 403, "")
      conn.method in ["POST", "DELETE"] -> forward(conn, opts)
      true -> conn |> put_resp_header("allow", "POST, DELETE") |> send_resp(405, "")
    end
  end

  def call(conn, _opts), do: send_resp(conn, 404, "")

  # The listener's addresses are reachable from more than agentnet: a
  # `hassio` app or a LAN host routing to the board can reach the gateway
  # address too, so the source is checked. A spoofed agentnet source gets
  # its handshake's reply on agentnet, never back to the spoofer.
  defp local_peer?({127, _, _, _}), do: true
  defp local_peer?({172, 30, 40, _}), do: true
  defp local_peer?(_ip), do: false

  # The transport requires it: a browser page that rebinds a name to a
  # local address carries its own origin.
  defp local_origin?(conn) do
    case get_req_header(conn, "origin") do
      [] -> true
      [origin | _] -> URI.parse(origin).host in ["localhost", "127.0.0.1", "172.30.40.1"]
    end
  end

  defp forward(conn, opts) do
    if get_req_header(conn, @marker) == [],
      do: forward_to_hub(conn, opts),
      else: refuse_loop(conn, opts)
  end

  defp refuse_loop(conn, opts) do
    hub =
      case opts.hub.() do
        {:ok, url} -> " " <> Memory.redact(url)
        {:error, _message} -> ""
      end

    refuse(conn, 503, "memory hub URL#{hub} leads back to this board's own memory endpoint")
  end

  defp forward_to_hub(conn, opts) do
    with {:hub, {:ok, url}} <- {:hub, opts.hub.()},
         {:board, {:ok, board}} <- {:board, opts.board.()},
         {:body, {:ok, body, conn}} <-
           {:body, read_body(conn, length: @body_cap, read_timeout: @read_ms)} do
      proxy(conn, url, request_headers(conn, board), body, opts)
    else
      {:hub, {:error, message}} -> refuse(conn, 503, message)
      {:board, :error} -> refuse(conn, 503, "board id unavailable: no serial number")
      {:body, {:more, _partial, conn}} -> send_resp(conn, 413, "")
      {:body, {:error, _reason}} -> send_resp(conn, 400, "")
    end
  end

  defp proxy(conn, url, headers, body, opts) do
    acc = %{conn: conn, url: url, mode: nil, status: nil}

    conn.method
    |> Finch.build(url, headers, body)
    |> stream(acc, opts)
    |> finish()
  end

  # Finch raises with its pool down (the subtree mid-restart) or exhausted,
  # and exits if a pool dies under it, all before the first event. A raise
  # or exit in a callback would come out here too, so `relay/2` keeps them
  # in: past `send_chunked` the conn here is stale and a 502 a second
  # response.
  defp stream(request, acc, opts) do
    Finch.stream_while(request, opts.finch, acc, &relay/2, receive_timeout: opts.receive_timeout)
  rescue
    exception -> {:error, exception, acc}
  catch
    :exit, reason -> {:error, {:exit, reason}, acc}
  end

  defp request_headers(conn, board) do
    forwarded = for {name, value} <- conn.req_headers, name in @request_headers, do: {name, value}
    forwarded ++ [{"x-vagus-board", board}, {"x-vagus-task", task(conn)}, {@marker, "1"}]
  end

  defp task(conn) do
    conn = fetch_query_params(conn)
    header = List.first(get_req_header(conn, "x-vagus-task"))

    Enum.find([header, conn.query_params["task"]], &valid_task?/1) ||
      "peer:" <> to_string(:inet.ntoa(conn.remote_ip))
  end

  # The hub stores it with every memory, so one it would have to sanitise
  # counts as absent. Printable ASCII only, not any UTF-8: Mint refuses to
  # send a header byte outside it, which would fail the whole request.
  defp valid_task?(task) when is_binary(task), do: task =~ ~r/\A[\x20-\x7E]{1,256}\z/

  defp valid_task?(_task), do: false

  defp relay(event, acc) do
    event(event, acc)
  catch
    kind, reason ->
      Logger.warning(
        "Memory hub #{Memory.redact(acc.url)} response not relayed: " <>
          Exception.format_banner(kind, reason)
      )

      {:halt, %{acc | conn: halt(acc.conn), mode: :failed}}
  end

  defp event({:status, status}, acc), do: {:cont, %{acc | status: status}}

  defp event({:headers, headers}, acc) do
    conn =
      acc.conn
      # Plug's own default, which the hub did not send.
      |> delete_resp_header("cache-control")
      |> merge_resp_headers(
        for {name, value} <- headers, name in @response_headers, do: {name, value}
      )
      |> put_resp_header("x-accel-buffering", "no")

    {:cont, %{acc | conn: send_chunked(conn, acc.status), mode: :chunked}}
  end

  defp event({:data, data}, acc) do
    case chunk(acc.conn, data) do
      {:ok, conn} -> {:cont, %{acc | conn: conn}}
      {:error, _client_gone} -> {:halt, %{acc | conn: halt(acc.conn)}}
    end
  end

  defp event({:trailers, _trailers}, acc), do: {:cont, acc}

  defp finish({:ok, acc}), do: acc.conn

  defp finish({:error, error, %{mode: nil} = acc}) do
    url = Memory.redact(acc.url)
    Logger.warning("Memory hub #{url} unreachable: #{describe(error)}")
    refuse(acc.conn, 502, "memory hub #{url} unreachable: #{describe(error)}")
  end

  # The response has begun, so a second one would raise.
  defp finish({:error, error, acc}) do
    Logger.warning("Memory hub #{Memory.redact(acc.url)} stream ended early: #{describe(error)}")
    halt(acc.conn)
  end

  defp describe(%{__exception__: true} = exception), do: Exception.message(exception)
  defp describe(reason), do: inspect(reason)

  # A JSON body under an application/json type; the message names only a
  # redacted URL or a transport error.
  # sobelow_skip ["XSS.SendResp"]
  defp refuse(conn, status, message) do
    body = JSON.encode!(%{jsonrpc: "2.0", id: nil, error: %{code: -32_000, message: message}})

    conn
    |> delete_resp_header("cache-control")
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
  end
end
