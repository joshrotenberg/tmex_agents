defmodule TmexAgents.ScreenTest do
  use ExUnit.Case, async: true

  alias TmexAgents.Screen

  test "plain strips SGR and OSC 8 links" do
    assert Screen.plain("\e[38;5;244mab\e[0m \e]8;id=x;https://e.x\e\\link\e]8;;\e\\") ==
             "ab link"
  end

  test "dim detection skips colour parameters" do
    assert Screen.dim_after?("❯ \e[2mghost text\e[0m", 2)
    refute Screen.dim_after?("❯ typed text", 2)
    # 38;5;2 is a colour, not dim.
    refute Screen.dim_after?("❯ \e[38;5;2mgreen\e[0m", 2)
    refute Screen.dim_after?("❯ \e[2mdim\e[22mbright", 2)
    refute Screen.dim_after?("❯ ", 2)
  end
end
