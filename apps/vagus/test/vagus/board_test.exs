defmodule Vagus.BoardTest do
  use ExUnit.Case, async: true

  alias Vagus.Board

  test "a serial is the board's id, trimmed of boardid's newline" do
    assert Board.parse("f074e47f5606\n") == {:ok, "f074e47f5606"}
    assert Board.parse("113110024250911773") == {:ok, "113110024250911773"}
  end

  test "no serial, an empty one, or boardid's failure value is no id" do
    for serial <- [nil, "", "  \n", "unconfigured", "unconfigured\n", 42],
        do: assert(Board.parse(serial) == :error, inspect(serial))
  end
end
