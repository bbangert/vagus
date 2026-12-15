defmodule Vagus.Memory.ForwarderTest.Recorder do
  @moduledoc false
  use Agent

  def start_link(_opts), do: Agent.start_link(fn -> [] end, name: __MODULE__)
  def record(request), do: Agent.update(__MODULE__, &(&1 ++ [request]))
  def all, do: Agent.get(__MODULE__, & &1)
end

defmodule Vagus.Memory.ForwarderTest.Gate do
  @moduledoc false
  use Agent

  def start_link(_opts), do: Agent.start_link(fn -> nil end, name: __MODULE__)
  def register(pid), do: Agent.update(__MODULE__, fn _ -> pid end)

  def release do
    case Agent.get(__MODULE__, & &1) do
      nil -> :error
      pid -> send(pid, :release)
    end
  end
end

defmodule Vagus.Memory.ForwarderTest.Settings do
  @moduledoc false
  use Agent

  def start_link(_opts),
    do: Agent.start_link(fn -> %{hub: nil, board: :error} end, name: __MODULE__)

  def put(key, value), do: Agent.update(__MODULE__, &Map.put(&1, key, value))
  def get(key), do: Agent.get(__MODULE__, &Map.get(&1, key))
  def hub, do: Agent.get(__MODULE__, & &1.hub)
  def board, do: Agent.get(__MODULE__, & &1.board)
end

defmodule Vagus.Memory.ForwarderTest.FakeHub do
  @moduledoc false
  use Plug.Router

  alias Vagus.Memory.ForwarderTest.{Gate, Recorder}

  plug(:match)
  plug(:dispatch)

  post "/gated/mcp" do
    Gate.register(self())

    conn =
      conn
      |> delete_resp_header("cache-control")
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    {:ok, conn} = chunk(conn, "data: one\n\n")

    # Past Finch's 5 s pool timeout, which the full-pool test waits out.
    receive do
      :release -> :ok
    after
      15_000 -> :ok
    end

    {:ok, conn} = chunk(conn, "data: two\n\n")
    conn
  end

  post "/crash/mcp" do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    {:ok, _conn} = chunk(conn, "data: one\n\n")
    raise "simulated hub crash mid-stream"
  end

  post "/slow/mcp" do
    Process.sleep(3_000)
    send_resp(conn, 200, "")
  end

  # Keeps sending after the release until the forwarder stops reading.
  post "/drip/mcp" do
    Gate.register(self())

    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> send_chunked(200)

    {:ok, conn} = chunk(conn, "data: one\n\n")

    receive do
      :release -> :ok
    after
      5_000 -> :ok
    end

    Enum.reduce_while(1..500, conn, fn _n, conn ->
      Process.sleep(10)

      case chunk(conn, "data: more\n\n") do
        {:ok, conn} -> {:cont, conn}
        {:error, _closed} -> {:halt, conn}
      end
    end)
  end

  post "/status/:code/mcp" do
    conn
    |> delete_resp_header("cache-control")
    |> put_resp_content_type("application/json")
    |> send_resp(String.to_integer(code), ~s({"error":"status #{code}"}))
  end

  post "/no-content/mcp" do
    send_resp(conn, 204, "")
  end

  match _ do
    {:ok, body, conn} = read_body(conn, length: 2_000_000)

    Recorder.record(%{
      method: conn.method,
      path: conn.request_path,
      query: conn.query_string,
      headers: conn.req_headers,
      body: body
    })

    conn
    |> delete_resp_header("cache-control")
    |> put_resp_header("content-type", "text/event-stream; charset=utf-8")
    |> put_resp_header("mcp-session-id", "session-hub-1")
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("set-cookie", "hub=1")
    |> put_resp_header("x-hub-internal", "secret")
    |> send_resp(200, "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n")
  end
end

defmodule Vagus.Memory.ForwarderTest.Probe do
  @moduledoc false
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, opts) do
    conn = Vagus.Memory.Forwarder.call(conn, Vagus.Memory.Forwarder.init(opts[:forwarder]))
    send(opts[:test], {:served, conn})
    conn
  end
end

defmodule Vagus.Memory.ForwarderTest.ChunkRaises do
  @moduledoc false
  # Plug.Conn.chunk/2 raises ArgumentError on a conn in the wrong state.
  def chunk(_state, _body), do: raise(ArgumentError, "relay failed")

  defdelegate send_resp(state, status, headers, body), to: Plug.Adapters.Test.Conn
  defdelegate send_chunked(state, status, headers), to: Plug.Adapters.Test.Conn
  defdelegate read_req_body(state, opts), to: Plug.Adapters.Test.Conn
  defdelegate get_peer_data(state), to: Plug.Adapters.Test.Conn
  defdelegate get_http_protocol(state), to: Plug.Adapters.Test.Conn
end

defmodule Vagus.Memory.ForwarderTest do
  # Not async: the agents and the vagus_memory app are global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Test
  import Vagus.AppFixtures

  alias Vagus.App
  alias Vagus.Memory.Forwarder
  alias Vagus.Memory.ForwarderTest.{FakeHub, Gate, Recorder, Settings}

  @client __MODULE__.Client
  @pool __MODULE__.Pool

  setup do
    start_supervised!(Recorder)
    start_supervised!(Gate)
    start_supervised!(Settings)
    start_supervised!({Finch, name: @client})

    start_supervised!({Finch, Vagus.Memory.pool(@pool)})

    hub =
      start_supervised!({Bandit, plug: FakeHub, port: 0, ip: :loopback, startup_log: false},
        id: :hub
      )

    hub_base = "http://127.0.0.1:#{port(hub)}"
    Settings.put(:hub, {:ok, hub_base <> "/memory/mcp"})
    Settings.put(:board, {:ok, "board-1"})

    base =
      start_forwarder(:forwarder, finch: @pool, hub: &Settings.hub/0, board: &Settings.board/0)

    %{base: base, hub_base: hub_base}
  end

  defp start_forwarder(id, opts) do
    {plug, opts} = Keyword.pop(opts, :plug)
    plug = plug && put_elem(plug, 1, Keyword.put(elem(plug, 1), :forwarder, opts))

    pid =
      start_supervised!(
        {Bandit,
         plug: plug || {Forwarder, opts},
         port: 0,
         ip: :loopback,
         startup_log: false,
         http_options: [compress: false]},
        id: id
      )

    "http://127.0.0.1:#{port(pid)}"
  end

  defp port(bandit) do
    {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)
    port
  end

  defp request(method, url, headers, body \\ nil) do
    {:ok, response} =
      method
      |> Finch.build(url, headers, body)
      |> Finch.request(@client, receive_timeout: 5_000)

    response
  end

  defp header(headers, name), do: for({^name, value} <- headers, do: value)

  defp rpc_error(response) do
    assert ["application/json" <> _] = header(response.headers, "content-type")
    assert %{"jsonrpc" => "2.0", "id" => nil, "error" => error} = JSON.decode!(response.body)
    assert error["code"] == -32_000
    error["message"]
  end

  defp wait_for_gate(tries \\ 500) do
    cond do
      Agent.get(Gate, & &1) != nil ->
        :ok

      tries > 0 ->
        Process.sleep(10)
        wait_for_gate(tries - 1)

      true ->
        flunk("the gated hub was never reached")
    end
  end

  defp recv_until(socket, marker, seen \\ "") do
    if seen =~ marker do
      :ok
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
      recv_until(socket, marker, seen <> data)
    end
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  describe "the request it sends the hub" do
    test "carries the allowlisted headers and the body, the board's id over any the client sent, and nothing else",
         %{base: base} do
      body = ~s({"jsonrpc":"2.0","id":1,"method":"tools/list"})

      request(
        :post,
        base <> "/mcp",
        [
          {"content-type", "application/json"},
          {"accept", "application/json, text/event-stream"},
          {"mcp-session-id", "session-client-1"},
          {"mcp-protocol-version", "2025-11-25"},
          {"last-event-id", "7"},
          {"x-vagus-board", "spoofed"},
          {"x-vagus-task", "fix-the-kettle"},
          {"x-vagus-admin", "1"},
          {"authorization", "Bearer leaked"},
          {"cookie", "a=b"},
          {"x-forwarded-for", "10.0.0.1"}
        ],
        body
      )

      assert [hub] = Recorder.all()
      assert hub.method == "POST"
      assert hub.path == "/memory/mcp"
      assert hub.body == body
      assert header(hub.headers, "content-type") == ["application/json"]
      assert header(hub.headers, "accept") == ["application/json, text/event-stream"]
      assert header(hub.headers, "mcp-session-id") == ["session-client-1"]
      assert header(hub.headers, "mcp-protocol-version") == ["2025-11-25"]
      assert header(hub.headers, "last-event-id") == ["7"]
      assert header(hub.headers, "x-vagus-board") == ["board-1"]
      assert header(hub.headers, "x-vagus-task") == ["fix-the-kettle"]

      for name <- ["x-vagus-admin", "authorization", "cookie", "x-forwarded-for"],
          do: assert(header(hub.headers, name) == [], name)
    end

    test "names the task from ?task= when the header is absent or not a sane name, else the peer",
         %{base: base} do
      long = String.duplicate("t", 257)

      cases = [
        {[], "/mcp?task=from-query", "from-query"},
        {[{"x-vagus-task", ""}], "/mcp?task=from-query", "from-query"},
        {[{"x-vagus-task", "bad\ttask"}], "/mcp?task=from-query", "from-query"},
        {[{"x-vagus-task", long}], "/mcp?task=from-query", "from-query"},
        {[], "/mcp?task=bad%7Ftask", "peer:127.0.0.1"},
        {[], "/mcp?task=caf%C3%A9", "peer:127.0.0.1"},
        {[], "/mcp?task=a%0Ab", "peer:127.0.0.1"},
        {[{"x-vagus-task", String.duplicate("t", 256)}], "/mcp", String.duplicate("t", 256)},
        {[], "/mcp?task=", "peer:127.0.0.1"},
        {[], "/mcp", "peer:127.0.0.1"}
      ]

      for {headers, path, _expected} <- cases, do: request(:post, base <> path, headers, "{}")

      tasks = for hub <- Recorder.all(), do: header(hub.headers, "x-vagus-task")
      assert tasks == for({_headers, _path, expected} <- cases, do: [expected])
      assert Enum.all?(Recorder.all(), &(&1.query == ""))
    end

    test "goes to the hub URL as configured, its query included", %{
      base: base,
      hub_base: hub_base
    } do
      Settings.put(:hub, {:ok, hub_base <> "/memory/mcp?space=lab"})
      request(:post, base <> "/mcp?task=t1", [], "{}")

      assert [%{path: "/memory/mcp", query: "space=lab"}] = Recorder.all()
    end

    test "is marked as forwarded, so a second hop can be told from a client", %{base: base} do
      request(:post, base <> "/mcp", [], "{}")
      request(:delete, base <> "/mcp", [{"mcp-session-id", "s"}])

      assert [post, delete] = Recorder.all()
      assert header(post.headers, "x-vagus-forwarded") == ["1"]
      assert header(delete.headers, "x-vagus-forwarded") == ["1"]
    end

    test "a DELETE is forwarded with its session id", %{base: base} do
      response = request(:delete, base <> "/mcp", [{"mcp-session-id", "session-client-1"}])

      assert response.status == 200
      assert [%{method: "DELETE"} = hub] = Recorder.all()
      assert header(hub.headers, "mcp-session-id") == ["session-client-1"]
    end
  end

  describe "the response it sends the client" do
    setup do
      %{opts: Forwarder.init(finch: @pool, hub: &Settings.hub/0, board: &Settings.board/0)}
    end

    test "keeps the hub's status, body and allowlisted headers only, with Plug's defaults gone",
         %{base: base} do
      response = request(:post, base <> "/mcp", [], "{}")

      assert response.status == 200
      assert response.body == ~s(event: message\ndata: {"jsonrpc":"2.0","id":1,"result":{}}\n\n)
      assert header(response.headers, "content-type") == ["text/event-stream; charset=utf-8"]
      assert header(response.headers, "mcp-session-id") == ["session-hub-1"]
      assert header(response.headers, "cache-control") == ["no-store"]
      assert header(response.headers, "x-accel-buffering") == ["no"]
      assert header(response.headers, "set-cookie") == []
      assert header(response.headers, "x-hub-internal") == []
      assert header(response.headers, "vary") == []
      assert header(response.headers, "content-length") == []
    end

    test "is streamed: the hub's first event arrives while it still holds the second",
         %{base: base, hub_base: hub_base} do
      Settings.put(:hub, {:ok, hub_base <> "/gated/mcp"})
      test = self()

      task =
        Task.async(fn ->
          :post
          |> Finch.build(base <> "/mcp", [], "{}")
          |> Finch.stream(
            @client,
            [],
            fn
              {:data, data}, headers ->
                send(test, {:chunk, data})
                headers

              {:headers, headers}, _acc ->
                headers

              _event, headers ->
                headers
            end,
            receive_timeout: 5_000
          )
        end)

      assert_receive {:chunk, "data: one\n\n"}, 2_000
      refute_receive {:chunk, _}, 200
      Gate.release()
      assert_receive {:chunk, "data: two\n\n"}, 2_000
      assert {:ok, headers} = Task.await(task)
      # The hub sent none, so none of Plug's own default may appear.
      assert header(headers, "cache-control") == []
    end

    test "a bodiless hub status is answered without a body", %{base: base, hub_base: hub_base} do
      Settings.put(:hub, {:ok, hub_base <> "/no-content/mcp"})
      assert %{status: 204, body: ""} = request(:post, base <> "/mcp", [], "{}")
    end

    test "keeps a hub error status and its body", %{base: base, hub_base: hub_base} do
      for code <- [400, 404] do
        Settings.put(:hub, {:ok, hub_base <> "/status/#{code}/mcp"})
        response = request(:post, base <> "/mcp", [{"mcp-session-id", "expired"}], "{}")

        assert response.status == code
        assert response.body == ~s({"error":"status #{code}"})
        assert ["application/json" <> _] = header(response.headers, "content-type")
      end
    end

    test "a client that hangs up mid-stream ends the relay quietly",
         %{hub_base: hub_base} do
      Settings.put(:hub, {:ok, hub_base <> "/drip/mcp"})
      test = self()

      base =
        start_forwarder(:probed,
          plug: {__MODULE__.Probe, test: test},
          finch: @pool,
          hub: &Settings.hub/0,
          board: &Settings.board/0
        )

      %URI{port: port} = URI.parse(base)

      log =
        capture_log(fn ->
          {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

          :ok =
            :gen_tcp.send(
              socket,
              "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-length: 2\r\n\r\n{}"
            )

          :ok = recv_until(socket, "data: one")
          :ok = :gen_tcp.close(socket)
          Gate.release()

          assert_receive {:served, %Plug.Conn{state: :chunked, halted: true}}, 5_000
        end)

      refute log =~ "Memory hub"
    end

    test "a raise while relaying is not taken for an unreachable hub, nor answered again",
         %{opts: opts} do
      log =
        capture_log(fn ->
          conn =
            conn(:post, "/mcp", "{}")
            |> then(fn %{adapter: {_test, state}} = conn ->
              %{conn | adapter: {__MODULE__.ChunkRaises, state}}
            end)
            |> Forwarder.call(opts)

          assert conn.state == :chunked
          assert conn.status == 200
        end)

      assert log =~ "not relayed"
      refute log =~ "unreachable"
    end

    test "a hub that dies mid-stream ends the response, and the next request is served",
         %{base: base, hub_base: hub_base} do
      Settings.put(:hub, {:ok, hub_base <> "/crash/mcp"})

      log =
        capture_log(fn ->
          response = request(:post, base <> "/mcp", [], "{}")
          assert response.status == 200
          assert response.body == "data: one\n\n"
        end)

      assert log =~ "stream ended early"

      Settings.put(:hub, {:ok, hub_base <> "/memory/mcp"})
      assert %{status: 200} = request(:post, base <> "/mcp", [], "{}")
    end
  end

  describe "a failure" do
    test "with no hub URL is a 503 naming it, and the hub is not called", %{base: base} do
      Settings.put(:hub, {:error, "memory hub not configured"})
      response = request(:post, base <> "/mcp", [], "{}")

      assert response.status == 503
      assert rpc_error(response) == "memory hub not configured"
      assert Recorder.all() == []
    end

    test "with no board id is a 503, and the hub is not called", %{base: base} do
      Settings.put(:board, :error)
      response = request(:post, base <> "/mcp", [], "{}")

      assert response.status == 503
      assert rpc_error(response) =~ "board id"
      assert Recorder.all() == []
    end

    test "of a request already forwarded by a board is a 503 naming the redacted hub, with the hub not called",
         %{base: base} do
      Settings.put(:hub, {:ok, "http://user:secret@hub.example:4001/memory/mcp?k=v"})
      Settings.put(:board, :error)
      response = request(:post, base <> "/mcp", [{"x-vagus-forwarded", "1"}], "{}")

      assert response.status == 503
      message = rpc_error(response)
      assert message =~ "http://hub.example:4001/memory/mcp leads back to this board's own"
      refute message =~ "secret"
      refute message =~ "k=v"
      assert Recorder.all() == []

      Settings.put(:hub, {:error, "memory hub not configured"})
      response = request(:delete, base <> "/mcp", [{"x-vagus-forwarded", "1"}])

      assert response.status == 503

      assert rpc_error(response) ==
               "memory hub URL leads back to this board's own memory endpoint"
    end

    test "of a hub URL that reaches this listener by a path the static check cannot see is relayed from the second hop" do
      base =
        start_forwarder(:loop,
          plug: {Vagus.Memory.ForwarderTest.Probe, test: self()},
          finch: @pool,
          hub: fn -> Settings.get(:loop_hub) end,
          board: &Settings.board/0
        )

      Settings.put(:loop_hub, {:ok, base <> "/mcp"})

      {micros, response} =
        :timer.tc(fn -> request(:post, base <> "/mcp", [], ~s({"jsonrpc":"2.0","id":1})) end)

      assert response.status == 503
      assert rpc_error(response) =~ "leads back to this board's own memory endpoint"
      assert Recorder.all() == []
      assert_received {:served, %{status: 503}}
      assert_received {:served, %{status: 503}}
      refute_received {:served, _conn}
      assert micros < 2_000_000
    end

    test "to connect is a 502", %{base: base} do
      url = "http://127.0.0.1:#{free_port()}/memory/mcp"
      Settings.put(:hub, {:ok, url})

      {response, log} = with_log(fn -> request(:post, base <> "/mcp", [], "{}") end)

      assert response.status == 502
      assert rpc_error(response) =~ "memory hub #{url} unreachable"
      assert log =~ "unreachable"
    end

    test "names the hub without its credentials or query", %{base: base} do
      port = free_port()
      Settings.put(:hub, {:ok, "http://agent:hunter2@127.0.0.1:#{port}/memory/mcp?key=s3cret"})

      {response, log} = with_log(fn -> request(:post, base <> "/mcp", [], "{}") end)

      assert response.status == 502
      message = rpc_error(response)
      assert message =~ "memory hub http://127.0.0.1:#{port}/memory/mcp unreachable"

      for secret <- ["hunter2", "agent", "s3cret"] do
        refute message =~ secret
        refute log =~ secret
      end
    end

    test "of the hub to answer in time is a 502", %{hub_base: hub_base} do
      base =
        start_forwarder(:impatient,
          finch: @pool,
          hub: &Settings.hub/0,
          board: &Settings.board/0,
          receive_timeout: 300
        )

      Settings.put(:hub, {:ok, hub_base <> "/slow/mcp"})

      {response, _log} = with_log(fn -> request(:post, base <> "/mcp", [], "{}") end)

      assert response.status == 502
      assert rpc_error(response) =~ "unreachable"
    end

    test "of its pool is a 502" do
      base =
        start_forwarder(:poolless,
          finch: __MODULE__.NoSuchPool,
          hub: &Settings.hub/0,
          board: &Settings.board/0
        )

      {response, _log} = with_log(fn -> request(:post, base <> "/mcp", [], "{}") end)

      assert response.status == 502
      assert rpc_error(response) =~ "unreachable"
    end
  end

  describe "a full pool" do
    test "is a 502 once no connection frees up", %{hub_base: hub_base} do
      start_supervised!(
        {Finch, name: __MODULE__.OnePool, pools: %{default: [size: 1]}},
        id: :one_pool
      )

      base =
        start_forwarder(:one_pool_forwarder,
          finch: __MODULE__.OnePool,
          hub: &Settings.hub/0,
          board: &Settings.board/0
        )

      Settings.put(:hub, {:ok, hub_base <> "/gated/mcp"})

      holder =
        Task.async(fn ->
          :post
          |> Finch.build(base <> "/mcp", [], "{}")
          |> Finch.request(@client, receive_timeout: 20_000)
        end)

      wait_for_gate()

      {{:ok, response}, _log} =
        with_log(fn ->
          :post
          |> Finch.build(base <> "/mcp", [], "{}")
          |> Finch.request(@client, receive_timeout: 15_000)
        end)

      Gate.release()
      assert {:ok, %{status: 200}} = Task.await(holder)
      assert response.status == 502
      assert rpc_error(response) =~ "unreachable"
    end
  end

  test "the pool gives up connecting after 3 s" do
    pool = Vagus.Memory.pool(@pool)
    assert get_in(pool, [:pools, :default, :conn_opts, :transport_opts, :timeout]) == 3_000
  end

  describe "the boundary" do
    setup do
      %{opts: Forwarder.init(finch: @pool, hub: &Settings.hub/0, board: &Settings.board/0)}
    end

    test "refuses a peer outside loopback and agentnet", %{opts: opts} do
      for ip <- [{192, 168, 2, 10}, {172, 30, 32, 5}, {10, 0, 0, 1}] do
        conn = %{conn(:post, "/mcp", "{}") | remote_ip: ip} |> Forwarder.call(opts)
        assert conn.status == 403, inspect(ip)
      end

      assert Recorder.all() == []
    end

    test "serves loopback and agentnet peers", %{opts: opts} do
      for ip <- [{127, 0, 0, 1}, {172, 30, 40, 129}] do
        conn = %{conn(:post, "/mcp", "{}") | remote_ip: ip} |> Forwarder.call(opts)
        assert conn.status == 200, inspect(ip)
      end
    end

    test "refuses a foreign Origin and serves a local one", %{opts: opts} do
      refused =
        conn(:post, "/mcp", "{}")
        |> Plug.Conn.put_req_header("origin", "http://evil.example")
        |> Forwarder.call(opts)

      served =
        conn(:post, "/mcp", "{}")
        |> Plug.Conn.put_req_header("origin", "http://localhost:3000")
        |> Forwarder.call(opts)

      assert refused.status == 403
      assert served.status == 200
      assert length(Recorder.all()) == 1
    end

    test "answers 405 to other methods and 404 off /mcp", %{opts: opts} do
      for method <- [:get, :put, :patch] do
        conn = Forwarder.call(conn(method, "/mcp"), opts)
        assert conn.status == 405
        assert Plug.Conn.get_resp_header(conn, "allow") == ["POST, DELETE"]
      end

      assert Forwarder.call(conn(:post, "/other", "{}"), opts).status == 404
      assert Recorder.all() == []
    end

    test "refuses a body over 1 MiB with 413 and does not call the hub", %{base: base} do
      response = request(:post, base <> "/mcp", [], String.duplicate("x", 1_048_577))

      assert response.status == 413
      assert Recorder.all() == []
    end
  end

  describe "the hub URL from the vagus_memory app's options" do
    setup %{hub_base: hub_base} do
      {:ok, config} = Vagus.App.Units.builtin_config("vagus_memory")
      install_app(config)

      base =
        start_forwarder(:app_options, finch: @pool, board: &Settings.board/0)

      %{base: base, hub_base: hub_base}
    end

    test "applies to the next request, with no restart", %{base: base, hub_base: hub_base} do
      assert request(:post, base <> "/mcp", [], "{}").status == 503

      :ok = App.set("vagus_memory", options: %{"hub_url" => hub_base <> "/memory/mcp"})
      assert request(:post, base <> "/mcp", [], "{}").status == 200

      :ok = App.set("vagus_memory", options: %{"hub_url" => hub_base <> "/moved/mcp"})
      assert request(:post, base <> "/mcp", [], "{}").status == 200

      :ok = App.set("vagus_memory", options: %{})
      response = request(:post, base <> "/mcp", [], "{}")
      assert response.status == 503
      assert rpc_error(response) =~ "hub_url"

      assert Enum.map(Recorder.all(), & &1.path) == ["/memory/mcp", "/moved/mcp"]
    end

    test "an invalid one, or one naming this endpoint, is a 503 naming the URL", %{base: base} do
      for url <- [
            "ftp://hub.lan/mcp",
            "http:///mcp",
            "hub.lan:4001/mcp",
            "http://127.0.0.1:8890/mcp",
            "http://127.0.0.2:8890/mcp",
            "http://localhost:8890/mcp",
            "http://LOCALHOST:8890/mcp",
            "http://172.30.40.1:8890/mcp",
            "http://[::1]:8890/mcp"
          ] do
        :ok = App.set("vagus_memory", options: %{"hub_url" => url})
        response = request(:post, base <> "/mcp", [], "{}")
        assert response.status == 503, url
        assert rpc_error(response) =~ url
      end

      assert Recorder.all() == []
    end

    test "one with credentials is a 503 that does not repeat them", %{base: base} do
      :ok =
        App.set("vagus_memory", options: %{"hub_url" => "http://agent:hunter2@hub.lan/mcp?k=v"})

      response = request(:post, base <> "/mcp", [], "{}")
      assert response.status == 503
      message = rpc_error(response)
      assert message =~ "credentials"
      assert message =~ "http://hub.lan/mcp"
      refute message =~ "hunter2"
      refute message =~ "agent:"
      assert Recorder.all() == []
    end

    test "an app that does not answer is a 503 saying so, not an unset URL", %{base: base} do
      [{pid, _}] = Registry.lookup(Vagus.App.Directory, {:slug, "vagus_memory"})
      :ok = :sys.suspend(pid)
      on_exit(fn -> if Process.alive?(pid), do: :sys.resume(pid) end)

      response = request(:post, base <> "/mcp", [], "{}")
      :sys.resume(pid)

      assert response.status == 503
      assert rpc_error(response) =~ "did not answer"
    end

    test "set through the options route of the protected app, applies to the next request",
         %{base: base, hub_base: hub_base} do
      prev = Application.get_env(:vagus, :protected_apps)
      Application.put_env(:vagus, :protected_apps, ["vagus_memory"])
      on_exit(fn -> Application.put_env(:vagus, :protected_apps, prev || []) end)

      body = JSON.encode!(%{"options" => %{"hub_url" => hub_base <> "/memory/mcp"}})

      conn =
        conn(:post, "/addons/vagus_memory/options", body)
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("authorization", "Bearer #{Vagus.API.Token.get()}")
        |> Vagus.API.Router.call(Vagus.API.Router.init([]))

      assert conn.status == 200
      assert request(:post, base <> "/mcp", [], "{}").status == 200
      assert [%{path: "/memory/mcp"}] = Recorder.all()
    end

    test "the schema accepts hub_url and has no default" do
      {:ok, config} = Vagus.App.Units.builtin_config("vagus_memory")

      assert {:ok, %{}} =
               Vagus.Addon.OptionsSchema.effective(config.schema, config.options, %{})

      assert {:ok, %{"hub_url" => "http://hub.lan:4001/memory/mcp"}} =
               Vagus.Addon.OptionsSchema.effective(config.schema, config.options, %{
                 "hub_url" => "http://hub.lan:4001/memory/mcp"
               })

      assert {:error, _} =
               Vagus.Addon.OptionsSchema.effective(config.schema, config.options, %{
                 "hub_url" => "not a url"
               })
    end
  end
end
