defmodule Vagus.Resubscribe do
  @moduledoc """
  Keeps a subscription to a sibling server alive across that server's
  restarts.

  `Vagus.Runtime.Events` and `Vagus.Core.TokenStore` hold their subscriber
  sets in memory, so a restart of either silently drops every subscription
  — and the watchdogs that subscribed in their own `init/1` live in other
  subtrees, so nothing restarts *them* to subscribe again. A subscriber
  therefore monitors the server it subscribed to (`subscribe/2`) and, when
  that monitor fires, retries (`down/2` + `retry/3`) until the
  name-registered server is back.

  Retries only ever target a registered name — a local atom, `{:global, _}`,
  `{:via, _, _}` or `{name, node}` (a dead pid can never come back). At start-up (`start/4`) the caller says whether the server is
  *expected*: an expected server that isn't registered yet — it may be
  mid-restart while the subscriber's own supervisor is still starting it —
  is retried like a dropped one, while an unexpected one (a unit test
  without it, `:events_enabled` off) stays the documented "idle" case.
  """

  @retry_ms 1_000

  @typedoc "Arms a timer: `Process.send_after/3`'s shape."
  @type send_after :: (pid(), term(), non_neg_integer() -> term())

  @doc """
  Subscribes the calling process via `subscribe_fun.(server)` and monitors
  `server`. Returns the monitor ref, or `nil` when the server isn't running
  or the subscribe call exited.
  """
  @spec subscribe(GenServer.server(), (GenServer.server() -> term())) :: reference() | nil
  def subscribe(server, subscribe_fun) do
    case whereis(server) do
      nil ->
        nil

      target ->
        # Monitor first so a death between the two calls still reaches us.
        ref = Process.monitor(target)

        try do
          subscribe_fun.(server)
          ref
        catch
          :exit, _reason ->
            Process.demonitor(ref, [:flush])
            nil
        end
    end
  end

  @doc """
  The initial subscription: `subscribe/2`, and when that fails for a server
  the caller `expected?` to be running, the same `msg` retry `down/3` arms.
  """
  @spec start(GenServer.server(), (GenServer.server() -> term()), term(), boolean(), send_after()) ::
          reference() | nil
  def start(server, subscribe_fun, msg, expected?, send_after \\ &Process.send_after/3) do
    case subscribe(server, subscribe_fun) do
      nil when expected? -> down(server, msg, send_after)
      ref -> ref
    end
  end

  @doc """
  The subscribed server went down: arm a `msg` retry if it is
  name-registered (and so can come back). Returns `nil`, the new ref.

  `send_after` arms the retry timer (`Process.send_after/3` by default); a
  caller with its own timer seam passes it so a test decides when the retry
  fires instead of racing a real one-second timer.
  """
  @spec down(GenServer.server(), term(), send_after()) :: nil
  def down(server, msg, send_after \\ &Process.send_after/3) do
    if is_atom(server) or is_tuple(server), do: send_after.(self(), msg, @retry_ms)
    nil
  end

  @doc """
  Handles the `msg` retry armed by `down/3`: subscribes again, re-arming
  the retry (through the same `send_after`) while the server is still away.
  Returns the new monitor ref (`nil` while still retrying).
  """
  @spec retry(GenServer.server(), (GenServer.server() -> term()), term(), send_after()) ::
          reference() | nil
  def retry(server, subscribe_fun, msg, send_after \\ &Process.send_after/3) do
    case subscribe(server, subscribe_fun) do
      nil -> down(server, msg, send_after)
      ref -> ref
    end
  end

  # A local pid must be alive; any registered-name form resolves through
  # GenServer.whereis/1 (a remote `{name, node}` comes back as-is and is
  # monitored directly).
  defp whereis(pid) when is_pid(pid), do: if(Process.alive?(pid), do: pid)
  defp whereis(name) when is_atom(name) or is_tuple(name), do: GenServer.whereis(name)
  defp whereis(_other), do: nil
end
