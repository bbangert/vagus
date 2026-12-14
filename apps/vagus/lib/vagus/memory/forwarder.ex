defmodule Vagus.Memory.Forwarder do
  @moduledoc """
  The board's memory MCP endpoint, `/mcp`, as a reverse proxy to the memory
  hub (`Vagus.Memory.hub/0`), which holds the tools, the store and the MCP
  sessions for every board. This side keeps the boundary (peer, Origin, body
  cap) and stamps the caller's identity: `X-Vagus-Board` is always this
  board's (`Vagus.Board.id/0`), `X-Vagus-Task` the client's own if it is a
  sane one, else `?task=`, else `peer:<address>`.

  Only an allowlist of headers crosses in either direction, and the response
  is streamed chunk by chunk, since the hub answers in SSE. A failure is
  never answered locally: 503 while the hub URL or the board id is missing
  or invalid, 502 when the hub refuses, times out or the pool is down, each
  with a JSON-RPC error body naming the cause.

  Options (tests): `:finch`, `:hub` and `:board` (zero-arity funs shaped as
  `Vagus.Memory.hub/0` and `Vagus.Board.id/0`), `:receive_timeout`.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  @body_cap 1_048_576
  @read_ms 15_000
  # Far above the hub's own tool budget, so it only cuts off a hung hub.
  @receive_timeout 30_000
  @request_headers ~w(content-type accept mcp-session-id mcp-protocol-version last-event-id)
  @response_headers ~w(content-type mcp-session-id cache-control)

  @impl Plug
  def init(opts) do
    %{
      finch: Keyword.get(opts, :finch, Vagus.Memory.Finch),
      hub: Keyword.get(opts, :hub, &Vagus.Memory.hub/0),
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

  # Finch raises, or its pool manager exits, while its pool is down (the
  # subtree mid-restart); both happen before any response event, so the
  # conn is still unsent.
  defp proxy(conn, url, headers, body, opts) do
    acc = %{conn: conn, url: url, mode: nil, status: nil}

    Finch.build(conn.method, url, headers, body)
    |> Finch.stream_while(opts.finch, acc, &event/2, receive_timeout: opts.receive_timeout)
    |> finish()
  rescue
    exception in ArgumentError -> unreachable(conn, url, Exception.message(exception))
  catch
    :exit, reason -> unreachable(conn, url, inspect(reason))
  end

  defp request_headers(conn, board) do
    forwarded = for {name, value} <- conn.req_headers, name in @request_headers, do: {name, value}
    forwarded ++ [{"x-vagus-board", board}, {"x-vagus-task", task(conn)}]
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
      # The client hung up; nothing more to send it.
      {:error, _reason} -> {:halt, %{acc | conn: halt(acc.conn)}}
    end
  end

  defp event({:trailers, _trailers}, acc), do: {:cont, acc}

  defp finish({:ok, acc}), do: acc.conn

  defp finish({:error, error, %{mode: nil} = acc}),
    do: unreachable(acc.conn, acc.url, Exception.message(error))

  # The response has begun, so a second one would raise.
  defp finish({:error, error, acc}) do
    Logger.warning("Memory hub #{acc.url} stream ended early: #{Exception.message(error)}")
    halt(acc.conn)
  end

  defp unreachable(conn, url, reason) do
    Logger.warning("Memory hub #{url} unreachable: #{reason}")
    refuse(conn, 502, "memory hub #{url} unreachable: #{reason}")
  end

  # A JSON body under an application/json type; the message names only a
  # configured URL or a transport error.
  # sobelow_skip ["XSS.SendResp"]
  defp refuse(conn, status, message) do
    body = JSON.encode!(%{jsonrpc: "2.0", id: nil, error: %{code: -32_000, message: message}})

    conn
    |> delete_resp_header("cache-control")
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
  end
end
