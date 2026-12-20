defmodule TmexAgents.CodexParseTest do
  use ExUnit.Case, async: true

  alias TmexAgents.{Codex, Follower}

  @sessions Path.expand("../fixtures/codex/0.179.0/sessions", __DIR__)

  defp recorded(name) do
    Path.join(@sessions, name)
    |> File.stream!()
    |> Enum.flat_map(&Codex.parse_record(String.trim_trailing(&1, "\n")))
  end

  defp types(events), do: Enum.map(events, & &1.type)

  test "recorded two-turn rollout: prompt, final answer, end_turn per turn" do
    events = recorded("end_turn.jsonl")
    assert [:prompt, :text, :end_turn, :prompt, :text, :end_turn] = types(events)

    [p1, t1, e1, p2, _, e2] = events
    assert p1.data.text == "Reply with exactly: MARK-T1"
    assert t1.data.text == "MARK-T1"
    assert t1.data.message_id == e1.data.message_id
    assert e1.data.text == "MARK-T1"
    assert p2.data.text == "Reply with exactly: MARK-T2"
    assert e2.data.text == "MARK-T2"
    refute e1.data.message_id == e2.data.message_id
  end

  test "the follower sees no open turn after the recorded rollout" do
    {:ok, f, _} = Follower.read(Follower.new(Path.join(@sessions, "end_turn.jsonl")), Codex)
    refute f.open_turn?
  end

  defp line(type, payload),
    do:
      JSON.encode!(%{"timestamp" => "2026-12-19T00:00:00Z", "type" => type, "payload" => payload})

  test "a failed turn ends with an API error, not end_turn" do
    assert [%{type: :api_error} = e] =
             Codex.parse_record(
               line("event_msg", %{
                 "type" => "task_complete",
                 "turn_id" => "t1",
                 "error" => %{"message" => "usage limit"}
               })
             )

    assert e.data.text =~ "usage limit"
  end

  test "an aborted turn is an interrupt" do
    assert [%{type: :interrupted}] =
             Codex.parse_record(
               line("event_msg", %{
                 "type" => "turn_aborted",
                 "turn_id" => "t1",
                 "reason" => "interrupted"
               })
             )
  end

  test "tool calls and their outputs are events" do
    assert [%{type: :tool_use} = u] =
             Codex.parse_record(
               line("response_item", %{
                 "type" => "function_call",
                 "name" => "shell",
                 "arguments" => "{}",
                 "call_id" => "c1"
               })
             )

    assert u.data.id == "c1"

    assert [%{type: :tool_result}] =
             Codex.parse_record(
               line("response_item", %{"type" => "function_call_output", "call_id" => "c1"})
             )
  end

  test "unknown and malformed lines are ignored" do
    assert [] == Codex.parse_record("not json")
    assert [] == Codex.parse_record(line("event_msg", %{"type" => "token_count"}))
  end

  test "commentary is forwarded under its own key, so the result is the final answer" do
    msg = fn phase, text ->
      line("response_item", %{
        "type" => "message",
        "role" => "assistant",
        "phase" => phase,
        "content" => [%{"type" => "output_text", "text" => text}],
        "internal_chat_message_metadata_passthrough" => %{"turn_id" => "t1"}
      })
    end

    [c] = Codex.parse_record(msg.("commentary", "Checking"))
    [f] = Codex.parse_record(msg.("final_answer", "Done"))
    assert f.data.message_id == "t1"
    refute c.data.message_id == f.data.message_id
  end
end
