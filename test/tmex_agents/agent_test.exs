defmodule TmexAgents.AgentTest do
  use TmexAgents.AgentCase, async: true

  alias TmexAgents.Event
  alias TmexAgents.Hooks.Bridge
  alias TmexAgents.{Status, Turn}

  test "start, send, await: answer from the Stop hook", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    TmexAgents.subscribe(a)

    assert {:ok, %Turn{status: :running, origin: :api} = t} = TmexAgents.send(a, "hello there")

    assert {:ok, %Turn{status: :completed, text: "echo: hello there"}} =
             TmexAgents.await(t, timeout: 10_000)

    wait_status(a, :ready)

    evs = events(a)
    assert Enum.count(evs, &TmexAgents.Event.terminal?/1) == 1
    assert Enum.any?(evs, &(&1.type == :turn_started))
    assert Enum.any?(evs, &(&1.type == :text and &1.data.text == "echo: hello there"))
  end

  test "agents starting at once on one server share one live bridge", ctx do
    info = Tmex.Server.info(ctx.server)

    paths =
      1..8
      |> Enum.map(fn _ -> Task.async(fn -> Bridge.ensure(info) end) end)
      |> Enum.map(&Task.await/1)

    assert [{:ok, path}] = Enum.uniq(paths)
    assert {:ok, %File.Stat{type: :other}} = File.stat(path)

    a = start_fake(ctx, prompt: "after the race")

    assert {:ok, %Turn{status: :completed, text: "echo: after the race"}} =
             TmexAgents.await(a, timeout: 10_000)
  end

  test "first prompt from argv needs no typing", ctx do
    a = start_fake(ctx, prompt: "from argv")

    assert {:ok, %Turn{status: :completed, text: "echo: from argv"}} =
             TmexAgents.await(a, timeout: 10_000)
  end

  test "multi-line prompt is pasted and delivered intact", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "line one\nline two")
    assert {:ok, %Turn{text: "echo: line one\nline two"}} = TmexAgents.await(t, timeout: 10_000)
  end

  test "a send while a turn is open is refused, not queued", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "sleep 2")
    assert {:error, :not_sent, {:state, :busy, _}} = TmexAgents.send(a, "second")
    assert {:ok, %Turn{status: :completed}} = TmexAgents.await(t, timeout: 10_000)
  end

  test "interrupt ends the turn from the session file", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    TmexAgents.subscribe(a)
    {:ok, t} = TmexAgents.send(a, "sleep 20")
    assert :ok = TmexAgents.interrupt(a)

    assert {:ok, %Turn{status: :interrupted, error: :interrupted}} =
             TmexAgents.await(t, timeout: 10_000)

    wait_status(a, :ready)

    assert [%{type: :error, data: %{reason: :interrupted}}] =
             Enum.filter(events(a), &TmexAgents.Event.terminal?/1)
  end

  test "pane death ends the turn and stops the agent", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "die")

    assert {:ok, %Turn{status: :exited, error: {:exited, %{status: 3}}}} =
             TmexAgents.await(t, timeout: 10_000)

    assert %{status: :stopped, exit: %{status: 3}} = TmexAgents.info(a)
  end

  test "end record alone ends the turn (no Stop hook)", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "nohook please")

    assert {:ok, %Turn{status: :completed, text: "echo: nohook please"}} =
             TmexAgents.await(t, timeout: 10_000)
  end

  test "a transcript-only turn completes after later metadata has been read", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    assert :ok = TmexAgents.subscribe(a)
    prompt = "nohook with trailing metadata"
    answer = "echo: " <> prompt
    assert {:ok, %Turn{id: id} = turn} = TmexAgents.send(a, prompt)

    assert {:ok, %Turn{status: :completed, text: ^answer, usage: %{"output_tokens" => 3}}} =
             TmexAgents.await(turn, timeout: 5_000)

    assert %Status{status: :ready, turn: nil, last_turn: %{id: ^id, status: :completed}} =
             TmexAgents.status(a)

    assert [%Event{type: :result, turn: ^id, data: %{text: ^answer}}] =
             a |> events() |> Enum.filter(&Event.terminal?/1)
  end

  test "StopFailure fails the turn", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "fail")

    assert {:ok, %Turn{status: :failed, error: {:failed, _, _}}} =
             TmexAgents.await(t, timeout: 10_000)

    wait_status(a, :ready)
  end

  test "permission requests surface and are answered by hook", ctx do
    a = start_fake(ctx, permission_requests: :ask)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "permission")

    req = wait_request(a)
    assert req.tool == "Write"
    assert req.kind == :permission
    assert :ok = TmexAgents.respond(a, req.id, :allow_once)
    assert {:error, :unknown_request} = TmexAgents.respond(a, req.id, :allow_once)
    assert {:ok, %Turn{text: "permission: allow"}} = TmexAgents.await(t, timeout: 10_000)
  end

  test "a late status subscriber sees an open permission request and subsequent updates", ctx do
    a = start_fake(ctx, permission_requests: :ask)
    wait_status(a, :ready)
    assert {:ok, %Turn{id: turn_id}} = TmexAgents.send(a, "permission")

    req = wait_request(a)
    pending = [%{id: req.id, kind: :permission, turn: turn_id}]

    assert %Status{
             status: :busy,
             turn: %{id: ^turn_id, status: :running},
             last_turn: nil,
             lease: :programmatic,
             pending: ^pending,
             exit: nil
           } = TmexAgents.subscribe_status(a)

    refute_received {:tmex_agents_status, ^a, _}
    assert :ok = TmexAgents.respond(a, req.id, :deny)

    assert_receive {:tmex_agents_status, ^a,
                    %Status{status: :busy, pending: [], turn: %{id: ^turn_id, status: :running}}},
                   5_000

    assert_receive {:tmex_agents_status, ^a,
                    %Status{
                      status: :ready,
                      pending: [],
                      turn: nil,
                      last_turn: %{id: ^turn_id, status: :completed}
                    }},
                   10_000

    assert :ok = TmexAgents.unsubscribe_status(a)
    assert :ok = TmexAgents.yield(a)
    refute_received {:tmex_agents_status, ^a, _}
  end

  defp wait_request(a, tries \\ 100) do
    case TmexAgents.pending(a) do
      {:ok, [r | _]} -> r
      {:ok, []} when tries > 0 -> Process.sleep(50) && wait_request(a, tries - 1)
      other -> flunk("no request: #{inspect(other)}")
    end
  end

  test "no delivery proof is indeterminate and blocks", ctx do
    a = start_fake(ctx, delivery_timeout_ms: 1_500)
    wait_status(a, :ready)
    assert {:error, :indeterminate, :no_delivery_proof} = TmexAgents.send(a, "silent")
    assert %{status: :blocked, block: :no_delivery_proof} = TmexAgents.info(a)
    assert {:error, :not_sent, {:state, :blocked, _}} = TmexAgents.send(a, "again")
  end

  test "slash commands go through command/2 and the agent returns to ready", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    assert {:error, :not_sent, :use_command} = TmexAgents.send(a, "/compact")
    assert {:error, :not_sent, :not_a_command} = TmexAgents.command(a, "compact")
    assert :ok = TmexAgents.command(a, "/compact")
    wait_status(a, :ready)
  end

  test "a dialog on screen refuses the next send without typing", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "dialog")
    {:ok, _} = TmexAgents.await(t, timeout: 10_000)

    assert {:error, :not_sent, {:screen, {:dialog, _, _}}} =
             TmexAgents.send(a, "typed into a dialog?")
  end

  test "yield refuses sends until reclaim", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    assert :ok = TmexAgents.yield(a)
    assert {:error, :not_sent, {:state, :yielded, _}} = TmexAgents.send(a, "x")
    assert :ok = TmexAgents.reclaim(a)
    {:ok, t} = TmexAgents.send(a, "back")
    assert {:ok, %Turn{status: :completed}} = TmexAgents.await(t, timeout: 10_000)
  end

  test "stall timeout ends a quiet turn", ctx do
    a = start_fake(ctx, stall_timeout_ms: 500)
    wait_status(a, :ready)
    {:ok, t} = TmexAgents.send(a, "sleep 5")
    assert {:ok, %Turn{status: :stalled}} = TmexAgents.await(t, timeout: 10_000)
  end

  test "attach commands and stop", ctx do
    a = start_fake(ctx)
    wait_status(a, :ready)
    assert TmexAgents.attach_command(a, :watch) =~ " attach -r -t "
    refute TmexAgents.attach_command(a) =~ " -r "
    %{pane: pane} = TmexAgents.info(a)
    ref = Process.monitor(a)
    assert :ok = TmexAgents.stop(a)
    assert_receive {:DOWN, ^ref, :process, _, :normal}, 10_000
    assert {:error, _, _} = Tmex.capture(pane)
    assert :ok = TmexAgents.stop(a)
  end
end
