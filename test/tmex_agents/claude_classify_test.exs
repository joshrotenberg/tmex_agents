defmodule TmexAgents.ClaudeClassifyTest do
  use ExUnit.Case, async: true

  alias TmexAgents.{Claude, Fixture}

  @fixtures Path.wildcard(Path.expand("../fixtures/claude/*/*.json", __DIR__))

  test "fixtures exist" do
    refute Enum.empty?(@fixtures)
  end

  for path <- @fixtures do
    fixture = Fixture.load(path)

    test "#{fixture.cli_version}/#{fixture.name} (tmux #{fixture.tmux_version}) classifies as #{inspect(fixture.expect)}" do
      f = Fixture.load(unquote(path))
      got = Claude.classify(f.screen)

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

  test "paste_echo? sees a pasted draft" do
    f = Fixture.load(Path.expand("../fixtures/claude/2.1.352/draft.json", __DIR__))
    assert Claude.paste_echo?(f.screen, "fix the flaky test in lib/foo.ex")
    refute Claude.paste_echo?(f.screen, "something else entirely, not in the box")
  end

  test "the idle screen is not an echo of anything" do
    f = Fixture.load(Path.expand("../fixtures/claude/2.1.352/idle.json", __DIR__))
    refute Claude.paste_echo?(f.screen, "hello")
  end

  # Hand-written frames from the notes (C9, D4); replace with recordings
  # once `mix tmex_agents.record --auth-dir` has run.
  defp screen(rows), do: %Tmex.Screen{rows: rows, size: {100, length(rows)}}

  @rule String.duplicate("─", 60)

  test "a permission dialog below the transcript blocks (hand-written, C9)" do
    rows = [
      "⏺ Write(hello.txt)",
      @rule,
      " Create file",
      " hello.txt",
      " Do you want to create hello.txt?",
      " ❯ 1. Yes",
      "   2. Yes, allow all edits during this session (shift+tab)",
      "   3. No",
      "",
      " Esc to cancel · Tab to amend"
    ]

    assert {:dialog, :permission, %{selected: "1. Yes"}} = Claude.classify(screen(rows))
  end

  test "dialog text above a composer is stale (D4.8)" do
    rows = [
      " Do you want to create hello.txt?",
      " ❯ 1. Yes",
      "   2. No",
      " Esc to cancel",
      "⏺ Done.",
      @rule,
      "❯ ",
      @rule,
      "  ⏵⏵ don't ask on (shift+tab to cycle)"
    ]

    assert Claude.classify(screen(rows)) == :ready
  end

  test "a numbered draft in the composer is a draft, not a choice (D4)" do
    rows = [@rule, "❯ 1. first", "  2. second", @rule, "  footer"]
    assert {:draft, "1. first\n2. second"} = Claude.classify(screen(rows))
  end

  test "an unknown screen with no composer is :unknown" do
    assert Claude.classify(screen(["$ ", ""])) == :unknown
  end

  test "an unnumbered choice list with no composer falls back to :choice" do
    rows = ["Pick one", " ❯ 1. Alpha", "   2. Beta", " enter to confirm"]
    assert {:dialog, :choice, _} = Claude.classify(screen(rows))
  end

  test "a spinner row above the box reads busy (C5)" do
    rows = ["✻ Zigzagging… (5s · ↓ 138 tokens)", "", @rule, "❯ ", @rule, "  ⏵⏵ don't ask on"]
    assert Claude.classify(screen(rows)) == :busy
  end

  test "a done row above the box is not busy (C5)" do
    rows = ["✻ Sautéed for 5s · done 7:02 AM", "", @rule, "❯ ", @rule, "  ⏵⏵ don't ask on"]
    assert Claude.classify(screen(rows)) == :ready
  end
end
