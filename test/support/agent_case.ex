defmodule TmexAgents.AgentCase do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      import TmexAgents.AgentCase
      @moduletag :tmux
    end
  end

  setup do
    # Not start_supervised: supervised children stop before on_exit runs, and
    # agents must stop before their tmux server. on_exit runs in reverse order.
    {:ok, server} = GenServer.start(Tmex.Server, mode: :owned, size: {100, 30})
    on_exit(fn -> Tmex.Server.stop(server) end)

    root =
      Path.join(
        System.tmp_dir!(),
        "tmex-agents-test-" <> Base.encode16(:crypto.strong_rand_bytes(4))
      )

    work = Path.join(root, "work")
    File.mkdir_p!(work)
    on_exit(fn -> File.rm_rf(root) end)
    %{server: server, root: root, work: work}
  end

  @fake Path.expand("fake_claude.py", __DIR__)

  def start_fake(ctx, opts \\ []) do
    base = [
      cwd: ctx.work,
      config_dir: Path.join(ctx.root, "cfg"),
      command: [System.find_executable("python3"), @fake],
      check_version: false
    ]

    {:ok, agent} = TmexAgents.start(ctx.server, TmexAgents.Claude, Keyword.merge(base, opts))
    on_exit(fn -> TmexAgents.stop(agent) end)
    agent
  end

  def wait_status(agent, status, timeout \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    loop(agent, status, deadline)
  end

  defp loop(agent, status, deadline) do
    info = TmexAgents.info(agent)

    cond do
      info.status == status ->
        info

      System.monotonic_time(:millisecond) > deadline ->
        flunk(
          "status #{inspect(info.status)} (#{inspect(info.block)}), wanted #{inspect(status)}"
        )

      true ->
        Process.sleep(50) && loop(agent, status, deadline)
    end
  end

  def events(agent, acc \\ []) do
    receive do
      {:tmex_agents, ^agent, e} -> events(agent, [e | acc])
    after
      100 -> Enum.reverse(acc)
    end
  end
end
