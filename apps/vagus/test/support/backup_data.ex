defmodule Vagus.TestSupport.BackupData do
  @moduledoc false

  # Lists the `data/` tree of an extracted app, for asserting on it whole.
  def expand({:ok, %{addon: addon, tar: tar}}) do
    {:ok, items} = Vagus.Backup.fold_data(tar, [], &{:cont, [&1 | &2]})
    items = Enum.reverse(items)

    {:ok,
     %{
       addon: addon,
       data: for({:file, rel, content} <- items, do: {rel, content}),
       dirs: for({:dir, rel, mode} <- items, do: {rel, mode})
     }}
  end

  def expand(other), do: other
end
