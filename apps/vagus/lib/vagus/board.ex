defmodule Vagus.Board do
  @moduledoc """
  This board's identity to services off the board: `Nerves.Runtime.serial_number/0`,
  unique per board on every target (an Ethernet MAC, a SoC serial or an EEPROM
  serial). The hostname is never a fallback: it is only the serial's last
  four characters, so two boards can share one.
  """

  @cache {__MODULE__, :id}

  @doc """
  `:error` on a host or an unprovisioned board. A found id is kept for the
  VM's life, since each read of the serial runs `boardid`; a missing one is
  looked for again next time.
  """
  @spec id() :: {:ok, String.t()} | :error
  def id do
    case :persistent_term.get(@cache, nil) do
      nil ->
        with {:ok, id} <- parse(Nerves.Runtime.serial_number()) do
          :persistent_term.put(@cache, id)
          {:ok, id}
        end

      id ->
        {:ok, id}
    end
  end

  @doc "\"unconfigured\" is what `Nerves.Runtime.serial_number/0` answers when `boardid` fails."
  @spec parse(term()) :: {:ok, String.t()} | :error
  def parse(serial) when is_binary(serial) do
    case String.trim(serial) do
      "" -> :error
      "unconfigured" -> :error
      id -> {:ok, id}
    end
  end

  def parse(_serial), do: :error
end
