defmodule TmexAgents.ClaudeLiveTest do
  @moduledoc """
  One real Claude Code turn. Opt in with `mix test --include live`.

  Uses a private config directory, `TMEX_AGENTS_LIVE_CONFIG_DIR` (default
  `~/.local/state/tmex_agents/claude-live`), never `~/.claude`. Log in there
  once with `CLAUDE_CONFIG_DIR=<dir> claude auth login`. Model: haiku,
  override with `TMEX_AGENTS_LIVE_MODEL`. Strict permissions, no tools,
  and no dialog is ever answered; the agent is stopped with Ctrl-C.
  """
  use ExUnit.Case, async: false

  alias TmexAgents.{Event, Turn}

  @moduletag :live
  @moduletag timeout: 180_000

  setup do
    {:ok, server} = GenServer.start(Tmex.Server, mode: :owned, size: {120, 40})
    on_exit(fn -> Tmex.Server.stop(server) end)

    root =
      Path.join(
        System.tmp_dir!(),
        "tmex-agents-live-" <> Base.encode16(:crypto.strong_rand_bytes(4))
      )

    work = Path.join(root, "work")
    File.mkdir_p!(work)
    on_exit(fn -> File.rm_rf(root) end)

    config_dir =
      System.get_env("TMEX_AGENTS_LIVE_CONFIG_DIR") ||
        Path.expand("~/.local/state/tmex_agents/claude-live")

    %{server: server, work: work, config_dir: config_dir}
  end

  test "a trivial prompt round trip with real Claude Code", ctx do
    {:ok, agent} =
      TmexAgents.start(ctx.server, TmexAgents.Claude,
        cwd: ctx.work,
        config_dir: ctx.config_dir,
        model: System.get_env("TMEX_AGENTS_LIVE_MODEL", "haiku"),
        allowed_tools: [],
        disallowed_tools: ["Bash", "Write", "Edit"]
      )

    on_exit(fn -> TmexAgents.stop(agent) end)
    TmexAgents.subscribe(agent)

    assert_ready(agent, 60_000)

    {:ok, %Turn{} = turn} =
      TmexAgents.send(agent, "Reply with exactly the word pong and nothing else.")

    {:ok, done} = TmexAgents.await(turn, timeout: 120_000)

    events = drain(agent)
    terminal = Enum.filter(events, &Event.terminal?/1)
    IO.puts("\nlive: #{inspect(Map.take(done, [:status, :text, :error, :usage]))}")
    IO.puts("live: events #{inspect(Enum.map(events, & &1.type))}")

    assert length(terminal) == 1

    # Text and usage from the session file land before the result.
    types = Enum.map(events, & &1.type)
    assert :text in types
    assert Enum.find_index(types, &(&1 == :text)) < Enum.find_index(types, &(&1 == :result))

    case done.status do
      :completed ->
        assert done.text =~ ~r/pong/i
        assert is_map(done.usage)

      :failed ->
        flunk("""
        the turn failed: #{inspect(done.error)}
        If this is an authentication error, log in once in the private config dir:
          CLAUDE_CONFIG_DIR=#{ctx.config_dir} claude auth login
        """)
    end

    # A second turn reuses the session.
    {:ok, t2} = TmexAgents.send(agent, "Now reply with exactly the word ping.")
    assert {:ok, %Turn{status: :completed, text: text}} = TmexAgents.await(t2, timeout: 120_000)
    assert text =~ ~r/ping/i

    info = TmexAgents.info(agent)
    assert File.exists?(info.session_file)
    assert :ok = TmexAgents.stop(agent)
  end

  defp assert_ready(agent, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn -> TmexAgents.info(agent) end)
    |> Enum.find(fn info ->
      cond do
        info.status == :ready ->
          true

        info.status in [:blocked, :stopped] ->
          flunk("agent #{info.status}: #{inspect(info.block || info.exit)}")

        System.monotonic_time(:millisecond) > deadline ->
          flunk("not ready: #{inspect(info.status)}")

        true ->
          Process.sleep(100) && false
      end
    end)
  end

  defp drain(agent, acc \\ []) do
    receive do
      {:tmex_agents, ^agent, e} -> drain(agent, [e | acc])
    after
      200 -> Enum.reverse(acc)
    end
  end
end
