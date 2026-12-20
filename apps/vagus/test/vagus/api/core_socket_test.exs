defmodule Vagus.API.CoreSocketTest do
  # async: false — path/0 reads the global app env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Test

  alias Vagus.API.{CoreSocket, Listener}

  defp socket_path(context) do
    dir = Path.join(System.tmp_dir!(), "vcs_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    Map.put(context, :path, Path.join([dir, "api", "supervisor.sock"]))
  end

  defp start_listener(options) do
    id = System.unique_integer([:positive])

    {:ok, sup} =
      start_supervised({DynamicSupervisor, name: :"core_socket_sup_#{id}"}, id: {:sup, id})

    options =
      Keyword.merge(options,
        name: nil,
        supervisor: sup,
        listener_name: :"core_socket_bandit_#{id}"
      )

    {listener, _log} =
      with_log(fn -> start_supervised!({Listener, options}, id: {:listener, id}) end)

    # The bind happens in the `{:continue, :listen}` after `init/1`.
    %{listener_pid: bandit} = :sys.get_state(listener)
    bandit
  end

  defp get(address, port, path) do
    {:ok, socket} = :gen_tcp.connect(address, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "GET #{path} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n"
      )

    {:ok, response} = recv_all(socket, "")
    :gen_tcp.close(socket)
    [status_line | _rest] = String.split(response, "\r\n")
    [_http, status | _reason] = String.split(status_line, " ")
    String.to_integer(status)
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> recv_all(socket, acc <> data)
      {:error, :closed} -> {:ok, acc}
      {:error, reason} -> {:error, reason}
    end
  end

  describe "path/0" do
    setup do
      original = Application.get_env(:vagus, :api_core_socket_path)

      on_exit(fn ->
        if original,
          do: Application.put_env(:vagus, :api_core_socket_path, original),
          else: Application.delete_env(:vagus, :api_core_socket_path)
      end)
    end

    test "unset means no socket" do
      Application.delete_env(:vagus, :api_core_socket_path)
      assert CoreSocket.path() == nil
    end

    test "a path under the directory bound into Core is used" do
      Application.put_env(:vagus, :api_core_socket_path, "/run/supervisor/api/supervisor.sock")
      assert CoreSocket.path() == "/run/supervisor/api/supervisor.sock"
    end

    test "a path Core could not open is refused, so Core is never told about it" do
      Application.put_env(:vagus, :api_core_socket_path, "/run/elsewhere/supervisor.sock")

      assert capture_log(fn -> assert CoreSocket.path() == nil end) =~ "not under /run/supervisor"
    end

    test "a path that climbs out of the directory is refused" do
      Application.put_env(
        :vagus,
        :api_core_socket_path,
        "/run/supervisor/../../tmp/supervisor.sock"
      )

      assert capture_log(fn -> assert CoreSocket.path() == nil end) =~ "not under /run/supervisor"
    end

    test "a path that stays inside the directory comes back normalized" do
      Application.put_env(
        :vagus,
        :api_core_socket_path,
        "/run/supervisor/api/../api/supervisor.sock"
      )

      assert CoreSocket.path() == "/run/supervisor/api/supervisor.sock"
    end
  end

  describe "principal/1" do
    test "a marked request accepted on a unix socket is the Supervisor's caller" do
      conn =
        %{conn(:get, "/") | remote_ip: {:local, ""}}
        |> Plug.Conn.put_private(:vagus_api_core_socket, true)

      assert CoreSocket.principal(conn) == :supervisor
    end

    test "the mark on a TCP request names nobody" do
      conn = Plug.Conn.put_private(conn(:get, "/"), :vagus_api_core_socket, true)
      assert CoreSocket.principal(conn) == nil
    end

    test "an unmarked unix-socket request names nobody" do
      assert CoreSocket.principal(%{conn(:get, "/") | remote_ip: {:local, ""}}) == nil
    end
  end

  describe "the listener options" do
    test "bind the unix socket with no port, through this plug and starter" do
      options = Listener.bandit_options(CoreSocket.listener_options("/run/supervisor/api/s.sock"))

      assert options[:ip] == {:local, "/run/supervisor/api/s.sock"}
      assert options[:port] == 0
      assert options[:plug] == CoreSocket
    end
  end

  describe "against a real socket" do
    setup :socket_path

    test "a request with no token is answered as Core", %{path: path} do
      start_listener(CoreSocket.listener_options(path))

      assert get({:local, path}, 0, "/supervisor/info") == 200
    end

    test "the same request over TCP still needs a token" do
      bandit = start_listener(ip: {127, 0, 0, 1}, port: 0, plug: Vagus.API.Dispatcher)
      {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

      assert get({127, 0, 0, 1}, port, "/supervisor/info") == 401
    end

    test "this plug on a TCP listener names nobody either" do
      bandit = start_listener(ip: {127, 0, 0, 1}, port: 0, plug: CoreSocket)
      {:ok, {_address, port}} = ThousandIsland.listener_info(bandit)

      assert get({127, 0, 0, 1}, port, "/supervisor/info") == 401
    end

    test "the socket is 0600 in a 0700 directory", %{path: path} do
      start_listener(CoreSocket.listener_options(path))

      assert %File.Stat{type: :other, mode: mode} = File.stat!(path)
      assert Bitwise.band(mode, 0o777) == 0o600
      assert Bitwise.band(File.stat!(Path.dirname(path)).mode, 0o777) == 0o700
    end

    test "a file left at the path by a previous run is replaced", %{path: path} do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "stale")

      start_listener(CoreSocket.listener_options(path))

      assert get({:local, path}, 0, "/supervisor/ping") == 200
    end
  end
end
