defmodule TmexAgents.ClaudeParseTest do
  use ExUnit.Case, async: true

  alias TmexAgents.{Claude, Follower}

  @sessions Path.expand("../fixtures/claude/2.1.352/sessions", __DIR__)

  defp types(events), do: Enum.map(events, & &1.type)

  test "recorded failed turn (expired login): prompt, then an API error that closes the turn" do
    events =
      Path.join(@sessions, "login_expired.jsonl")
      |> File.stream!()
      |> Enum.flat_map(&Claude.parse_record(String.trim_trailing(&1, "\n")))

    assert [:prompt, :text, :api_error] = types(events)
    [prompt, _, err] = events
    assert prompt.data.text == "Reply with exactly the word pong."
    assert prompt.data.version == "2.1.352"
    assert err.data.text =~ "Login expired"
  end

  defp recorded(name) do
    Path.join(@sessions, name)
    |> File.stream!()
    |> Enum.flat_map(&Claude.parse_record(String.trim_trailing(&1, "\n")))
  end

  test "recorded completed turn: prompt, answer text, end_turn with usage" do
    events = recorded("end_turn.jsonl")
    assert [:prompt, :text, :end_turn] = types(events)
    [_, text, done] = events
    assert text.data.text =~ ~r/pong/i
    assert text.data.message_id == done.data.message_id
    assert is_map(done.data.usage)
  end

  test "recorded interrupt: the turn ends with an interrupt record and no end_turn" do
    events = recorded("interrupted.jsonl")
    assert hd(types(events)) == :prompt
    assert List.last(types(events)) == :interrupted
    refute :end_turn in types(events)
  end

  test "the follower sees no open turn after a recorded end_turn or interrupt" do
    for name <- ["end_turn.jsonl", "interrupted.jsonl"] do
      {:ok, f, _} = Follower.read(Follower.new(Path.join(@sessions, name)), Claude)
      refute f.open_turn?, name
    end
  end

  test "the follower reads the recorded file and ends with no open turn" do
    f = Follower.new(Path.join(@sessions, "login_expired.jsonl"))
    {:ok, f, events} = Follower.read(f, Claude)
    assert :prompt in types(events)
    refute f.open_turn?
  end

  defp line(map), do: JSON.encode!(map)

  test "assistant blocks share a message id; end_turn ends the turn (C6)" do
    a = %{
      "type" => "assistant",
      "uuid" => "u2",
      "message" => %{
        "id" => "m1",
        "content" => [%{"type" => "text", "text" => "hi"}],
        "stop_reason" => "end_turn",
        "usage" => %{"output_tokens" => 1}
      }
    }

    assert [
             %{type: :text, data: %{text: "hi", message_id: "m1"}},
             %{type: :end_turn, data: %{usage: %{"output_tokens" => 1}}}
           ] = Claude.parse_record(line(a))
  end

  test "tool_use rows do not end the turn" do
    a = %{
      "type" => "assistant",
      "message" => %{
        "id" => "m1",
        "content" => [%{"type" => "tool_use", "name" => "Read", "id" => "t1", "input" => %{}}],
        "stop_reason" => "tool_use"
      }
    }

    assert [%{type: :tool_use, data: %{name: "Read"}}] = Claude.parse_record(line(a))
  end

  test "interrupt markers (C6)" do
    for t <- ["[Request interrupted by user]", "[Request interrupted by user for tool use]"] do
      u = %{"type" => "user", "message" => %{"content" => [%{"type" => "text", "text" => t}]}}
      assert [%{type: :interrupted}] = Claude.parse_record(line(u))
    end
  end

  test "skipped rows: sidechain, meta, synthetic model, task notifications" do
    assert [] =
             Claude.parse_record(
               line(%{"type" => "user", "isSidechain" => true, "message" => %{"content" => "x"}})
             )

    assert [] =
             Claude.parse_record(
               line(%{"type" => "user", "isMeta" => true, "message" => %{"content" => "x"}})
             )

    assert [] =
             Claude.parse_record(
               line(%{
                 "type" => "user",
                 "message" => %{"content" => "<task-notification>x</task-notification>"}
               })
             )

    assert [] =
             Claude.parse_record(
               line(%{
                 "type" => "assistant",
                 "message" => %{
                   "model" => "<synthetic>",
                   "content" => [%{"type" => "text", "text" => "No response requested."}]
                 }
               })
             )
  end

  test "pasted_content framing is stripped, inner whitespace kept (C4)" do
    assert Claude.strip_paste(
             ~s(\n\n<pasted_content id="a1f3">\n  two\n lines\n</pasted_content id="a1f3">\n)
           ) == "  two\n lines"

    assert Claude.strip_paste(~s(<pasted_content id="1">body</pasted_content>)) == "body"
    assert Claude.strip_paste("plain") == "plain"
  end

  test "garbage lines parse to nothing" do
    assert [] = Claude.parse_record("not json")
    assert [] = Claude.parse_record(~s({"type": "user"}))
  end

  test "a prefilter-free parser accepts spaced JSON (D3)" do
    assert [%{type: :prompt}] =
             Claude.parse_record(~s({"type": "user", "message": {"content": "hello"}}))
  end
end
