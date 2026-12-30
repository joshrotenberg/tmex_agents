defmodule TmexAgents.CodexClassifyTest do
  use ExUnit.Case, async: true

  alias TmexAgents.{Codex, Fixture}

  @fixtures Path.wildcard(Path.expand("../fixtures/codex/*/*.json", __DIR__))

  test "fixtures exist" do
    refute Enum.empty?(@fixtures)
  end

  for path <- @fixtures do
    fixture = Fixture.load(path)

    test "#{fixture.cli_version}/#{fixture.name} (tmux #{fixture.tmux_version}) classifies as #{inspect(fixture.expect)}" do
      f = Fixture.load(unquote(path))
      got = Codex.classify(f.screen)

      case f.expect do
        {:dialog, kind} ->
          assert {:dialog, ^kind, _} = got

        {:draft, text} ->
          assert {:draft, draft} = got
          assert String.contains?(draft, text)

        other ->
          assert got == other
      end
    end
  end

  test "a multi-line draft keeps its blank line" do
    f = Fixture.load(Path.expand("../fixtures/codex/0.179.0/draft_blank_line.json", __DIR__))
    assert {:draft, "Reply from b to prompt p-2:\n\nAB-1"} = Codex.classify(f.screen)
  end

  test "paste_echo? sees a pasted draft and not the idle placeholder" do
    draft = Fixture.load(Path.expand("../fixtures/codex/0.179.0/draft.json", __DIR__))
    idle = Fixture.load(Path.expand("../fixtures/codex/0.179.0/idle.json", __DIR__))
    assert Codex.paste_echo?(draft.screen, "fix the flaky test in lib/foo.ex")
    refute Codex.paste_echo?(idle.screen, "fix the flaky test in lib/foo.ex")
  end

  defp load(name),
    do: Fixture.load(Path.expand("../fixtures/codex/0.179.0/#{name}.json", __DIR__))

  # Replace the first row whose plain text contains `match` with `row`.
  defp swap(%{screen: sc} = f, match, row) do
    i = Enum.find_index(sc.rows, &String.contains?(TmexAgents.Screen.plain(&1), match))
    assert i, "no row with #{inspect(match)}"
    %{f | screen: %{sc | rows: List.replace_at(sc.rows, i, row)}}
  end

  test "transcript text mentioning esc to interrupt is not the busy row" do
    f = load("after_turn")
    [last | _] = after_rows(f)
    f = swap(f, String.trim(last), "• Press esc to interrupt")
    assert Codex.classify(f.screen) == :ready
  end

  defp after_rows(f) do
    rows = TmexAgents.Screen.plain_rows(f.screen.rows)

    i =
      rows
      |> Enum.with_index()
      |> Enum.filter(&String.starts_with?(elem(&1, 0), "›"))
      |> List.last()
      |> elem(1)

    rows |> Enum.take(i - 1) |> Enum.reverse() |> Enum.reject(&(String.trim(&1) == ""))
  end

  test "a draft whose first line is all dashes is still a draft" do
    f = swap(load("draft"), "fix the flaky test", "› " <> String.duplicate("─", 40))
    assert {:draft, _} = Codex.classify(f.screen)
  end

  test "dialog text inside a draft is not a dialog" do
    f = swap(load("draft_blank_line"), "AB-1", "  Trust this folder?")
    assert {:draft, draft} = Codex.classify(f.screen)
    assert draft =~ "Trust this folder?"
  end

  test "paste_echo? sees a draft whose last word wraps across rows" do
    f = load("draft")
    sc = f.screen
    i = Enum.find_index(sc.rows, &String.contains?(TmexAgents.Screen.plain(&1), "fix the flaky"))

    rows =
      sc.rows
      |> List.replace_at(i, "› run lib/some/very/long/path/to/a/mod")
      |> List.insert_at(i + 1, "  ule_name_test.exs")

    sc = %{sc | rows: Enum.take(rows, length(sc.rows))}
    assert Codex.paste_echo?(sc, "run lib/some/very/long/path/to/a/module_name_test.exs")
  end
end
