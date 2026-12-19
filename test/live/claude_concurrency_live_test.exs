defmodule TmexAgents.ClaudeConcurrencyLiveTest do
  @moduledoc """
  Several real Claude Code agents started at once on one tmux server, all
  sharing one config directory, each in its own folder. Opt in with
  `mix test --include live`.

  Same environment as `TmexAgents.ClaudeLiveTest`: `TMEX_AGENTS_LIVE_CONFIG_DIR`
  (default: the shared `claude-live` directory) and `TMEX_AGENTS_LIVE_MODEL`
  (default haiku). `TMEX_AGENTS_LIVE_AGENTS` sets how many agents (default 4).
  """
  use ExUnit.Case, async: false

  alias TmexAgents.{Event, Turn}

  @moduletag :live
  @moduletag timeout: 300_000

  setup do
    {:ok, server} = GenServer.start(Tmex.Server, mode: :owned, size: {120, 40})
    on_exit(fn -> Tmex.Server.stop(server) end)

    root =
      Path.join(
        System.tmp_dir!(),
        "tmex-agents-soak-" <> Base.encode16(:crypto.strong_rand_bytes(4))
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    config_dir =
      System.get_env("TMEX_AGENTS_LIVE_CONFIG_DIR") || TmexAgents.Claude.default_config_dir()

    n = String.to_integer(System.get_env("TMEX_AGENTS_LIVE_AGENTS", "4"))
    %{server: server, root: root, config_dir: config_dir, n: n}
  end

  test "agents started at once share a server and a config dir without interfering", ctx do
    words = for i <- 1..ctx.n, do: "token#{i}#{Base.encode16(:crypto.strong_rand_bytes(2))}"
    parent = self()

    # Start every agent at the same moment from separate processes, so the
    # hook bridge and the .claude.json preseed race for real.
    agents =
      words
      |> Enum.with_index(1)
      |> Enum.map(fn {word, i} ->
        work = Path.join(ctx.root, "work-#{i}")
        File.mkdir_p!(work)

        Task.async(fn ->
          {:ok, agent} =
            TmexAgents.start(ctx.server, TmexAgents.Claude,
              cwd: work,
              config_dir: ctx.config_dir,
              model: System.get_env("TMEX_AGENTS_LIVE_MODEL", "haiku"),
              allowed_tools: [],
              disallowed_tools: ["Bash", "Write", "Edit"]
            )

          :ok = GenServer.call(agent, {:subscribe, parent})
          {agent, word, work}
        end)
      end)
      |> Enum.map(&Task.await(&1, 30_000))

    on_exit(fn -> Enum.each(agents, fn {a, _, _} -> TmexAgents.stop(a) end) end)

    # No trust dialog blocks anyone: assert_ready fails on :blocked. The
    # entries in .claude.json are only reported, because the CLI itself
    # rewrites that file and can drop entries after startup (issue #10).
    report_trust(ctx.config_dir, agents)
    Enum.each(agents, fn {a, _, _} -> assert_ready(a, 90_000) end)

    # Send to all at once; each must answer with its own word only.
    turns =
      agents
      |> Enum.map(fn {a, word, _} ->
        Task.async(fn ->
          {:ok, %Turn{} = t} =
            TmexAgents.send(a, "Reply with exactly the word #{word} and nothing else.")

          {a, word, TmexAgents.await(t, timeout: 180_000)}
        end)
      end)
      |> Enum.map(&Task.await(&1, 200_000))

    events = drain(%{})

    for {a, word, {:ok, done}} <- turns do
      assert done.status == :completed,
             "agent #{inspect(a)} ended #{inspect(done.status)}: #{inspect(done.error)}"

      assert done.text =~ word

      for {_, other, _} <- agents, other != word do
        refute done.text =~ other, "agent answered with another agent's word"
      end

      mine = Map.get(events, a, [])
      assert Enum.count(mine, &Event.terminal?/1) == 1
    end

    # Clean stop: every agent process exits and leaves no agent directory.
    info = Tmex.Server.info(ctx.server)
    Enum.each(agents, fn {a, _, _} -> assert :ok = TmexAgents.stop(a) end)
    assert Path.wildcard(Path.join(info.dir, "agent-*")) == []
  end

  defp report_trust(config_dir, agents) do
    claude_json = Path.join(config_dir, ".claude.json") |> File.read!() |> JSON.decode!()

    missing =
      Enum.reject(agents, fn {_, _, work} ->
        {:ok, real} = TmexAgents.Claude.realpath(work)
        get_in(claude_json, ["projects", real, "hasTrustDialogAccepted"]) == true
      end)

    IO.puts("\nsoak: #{length(agents)} agents started, #{length(missing)} trust entries missing")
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

  defp drain(acc) do
    receive do
      {:tmex_agents, agent, e} -> drain(Map.update(acc, agent, [e], &(&1 ++ [e])))
    after
      300 -> acc
    end
  end
end
