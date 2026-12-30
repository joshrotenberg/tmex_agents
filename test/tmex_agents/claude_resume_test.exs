defmodule TmexAgents.ClaudeResumeTest do
  use TmexAgents.AgentCase, async: true

  alias TmexAgents.{Event, Status, Turn}

  test "a missing saved session exits before accepting a prompt", ctx do
    id = "11111111-2222-4333-8444-555555555555"
    resumed = start_fake(ctx, resume: id)

    assert {:error, :not_sent, {:state, state, _}} =
             TmexAgents.send(resumed, "should stay unsent")

    assert state in [:starting, :stopped]
    assert %{session_id: ^id, session_file: path} = wait_status(resumed, :stopped)

    assert %Status{
             status: :stopped,
             turn: nil,
             last_turn: nil,
             exit: %{status: 1, signal: nil, reason: :resume_unconfirmed}
           } = TmexAgents.subscribe_status(resumed)

    assert {:error, :no_turn} = TmexAgents.await(resumed)
    assert {:error, :not_sent, {:state, :stopped, _}} = TmexAgents.send(resumed, "also unsent")
    refute File.exists?(path)
  end

  test "a resume that opens a different session blocks input and transcript following", ctx do
    other = start_fake(ctx, prompt: "history from a different session")
    assert {:ok, %Turn{status: :completed}} = TmexAgents.await(other, timeout: 10_000)
    %{session_id: other_id, session_file: other_path} = TmexAgents.info(other)
    assert :ok = TmexAgents.stop(other)
    other_history = File.read!(other_path)

    requested = "11111111-2222-4333-8444-555555555555"

    resumed =
      start_fake(ctx,
        resume: requested,
        prompt: "keep this startup prompt unsent",
        env: %{"TMEX_FAKE_RESUME_SESSION_ID" => other_id}
      )

    assert %{
             pane: pane,
             block: :resume_session_mismatch,
             session_id: ^requested,
             session_file: path
           } = wait_status(resumed, :blocked)

    assert {:ok, _} =
             Tmex.Wait.until(pane, fn screen ->
               Enum.any?(screen.rows, &String.contains?(&1, "❯"))
             end)

    assert %Status{
             status: :blocked,
             block: :resume_session_mismatch,
             turn: nil,
             last_turn: %{status: :failed}
           } = TmexAgents.subscribe_status(resumed)

    assert {:error, :not_sent, {:state, :blocked, :resume_session_mismatch}} =
             TmexAgents.send(resumed, "keep this prompt unsent")

    assert {:error, :not_sent, {:state, :blocked, :resume_session_mismatch}} =
             TmexAgents.command(resumed, "/compact")

    assert {:error, :not_sent, :resume_unconfirmed} = TmexAgents.interrupt(resumed)
    assert {:error, :resume_session_mismatch} = TmexAgents.yield(resumed)
    assert {:error, :resume_unconfirmed} = TmexAgents.reclaim(resumed)

    assert {:ok, %Turn{status: :failed, error: {:not_sent, :resume_session_mismatch}}} =
             TmexAgents.await(resumed)

    assert :ok = TmexAgents.stop(resumed)

    assert path != other_path
    refute File.exists?(path)
    assert File.read!(other_path) == other_history
  end

  test "an explicit resume follows new turns in the saved transcript", ctx do
    original = start_fake(ctx, prompt: "before restart")

    assert {:ok, %Turn{status: :completed, text: "echo: before restart"}} =
             TmexAgents.await(original, timeout: 10_000)

    %{pane: original_pane, session_id: id, session_file: path} = TmexAgents.info(original)
    assert :ok = TmexAgents.stop(original)
    assert {:error, _, _} = Tmex.capture(original_pane)

    history = File.read!(path)
    offset = byte_size(history)
    assert [_, %{"type" => "assistant", "uuid" => previous_answer}] = records(history)

    {:ok, server} = GenServer.start(Tmex.Server, mode: :owned, size: {100, 30})
    on_exit(fn -> Tmex.Server.stop(server) end)
    resumed = start_fake(%{ctx | server: server}, resume: id)

    assert %{pane: pane, session_id: ^id, session_file: ^path} = wait_status(resumed, :ready)
    assert pane.socket != original_pane.socket

    assert %Status{status: :ready, turn: nil, last_turn: nil} =
             TmexAgents.subscribe_status(resumed)

    assert {:error, :no_turn} = TmexAgents.await(resumed)
    assert File.read!(path) == history
    assert :ok = TmexAgents.subscribe(resumed)

    # The resumed fixture sends the prompt hook and appends the answer without a Stop hook.
    prompt = "nohook after restart"
    answer = "echo: " <> prompt

    assert {:ok, %Turn{status: :running, offset: ^offset} = turn} =
             TmexAgents.send(resumed, prompt)

    assert {:ok, %Turn{status: :completed, text: ^answer, usage: %{"output_tokens" => 3}}} =
             TmexAgents.await(turn, timeout: 10_000)

    events = events(resumed)

    assert [%Event{type: :result, data: %{text: ^answer}}] =
             Enum.filter(events, &Event.terminal?/1)

    assert %Event{source: :file, data: %{text: ^answer}} = Enum.find(events, &(&1.type == :text))

    assert {^history, appended} = :erlang.split_binary(File.read!(path), offset)

    assert [
             %{
               "type" => "user",
               "parentUuid" => ^previous_answer,
               "sessionId" => ^id,
               "message" => %{"content" => ^prompt}
             },
             %{"type" => "assistant", "sessionId" => ^id}
           ] = records(appended)
  end

  test "a resume prompt waits for the composer and is submitted exactly once", ctx do
    original = start_fake(ctx, prompt: "saved turn")
    assert {:ok, %Turn{status: :completed}} = TmexAgents.await(original, timeout: 10_000)
    %{session_id: id, session_file: path} = TmexAgents.info(original)
    assert :ok = TmexAgents.stop(original)
    history = File.read!(path)
    offset = byte_size(history)
    prompt = "first prompt after resume"
    answer = "echo: " <> prompt
    release = Path.join(ctx.root, "draw-composer")
    new_workdir = Path.join(ctx.root, "other-workdir")
    File.mkdir!(new_workdir)

    resumed =
      start_fake(ctx,
        cwd: new_workdir,
        resume: id,
        prompt: prompt,
        env: %{"TMEX_FAKE_RESUME_RELEASE" => release, "TMEX_FAKE_RESUME_TRANSCRIPT" => path}
      )

    %{pane: pane} = TmexAgents.info(resumed)

    assert {:ok, _} =
             Tmex.Wait.until(pane, fn screen ->
               Enum.any?(screen.rows, &String.contains?(&1, "Waiting to draw the composer"))
             end)

    assert %{session_file: ^path} = TmexAgents.info(resumed)
    assert %Status{status: :starting, turn: %{status: :queued}} = TmexAgents.status(resumed)
    assert File.read!(path) == history

    assert :ok = TmexAgents.subscribe(resumed)
    File.touch!(release)

    assert {:ok, %Turn{status: :completed, origin: :api, text: ^answer, offset: ^offset}} =
             TmexAgents.await(resumed, timeout: 10_000)

    assert [%Event{type: :result, data: %{text: ^answer}}] =
             resumed |> events() |> Enum.filter(&Event.terminal?/1)

    assert {^history, appended} = :erlang.split_binary(File.read!(path), offset)
    assert [%{"message" => %{"content" => ^prompt}}, %{"type" => "assistant"}] = records(appended)
  end

  defp records(data) do
    data
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end
end
