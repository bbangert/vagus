defmodule Vagus.Memory.NativeAppTest do
  # Starts the real subtree under the app-global Native.Supervisor.
  use ExUnit.Case, async: false

  alias Vagus.Addon.Backend.Native

  @id "addon_vagus_memory"

  test "the native backend starts and stops the memory subtree with its own pool" do
    on_exit(fn -> Native.stop(@id) end)

    assert Native.start(@id) == :ok
    assert Native.start(@id) == :ok
    assert Native.state(@id) == {:ok, :running}

    subtree = Process.whereis(Module.concat(Vagus.Memory, @id))
    assert is_pid(subtree)
    assert [{Vagus.Memory.Finch, _pool, _type, [Finch]}] = Supervisor.which_children(subtree)
    assert is_pid(Process.whereis(Vagus.Memory.Finch))

    assert Native.stop(@id) == :ok
    assert Native.state(@id) == {:ok, :stopped}
    refute Process.alive?(subtree)
    assert Process.whereis(Vagus.Memory.Finch) == nil
  end
end
