defmodule TmexAgents.TmuxStatusTest do
  use TmexAgents.AgentCase, async: true

  alias Tmex.Transport.Cmd
  alias TmexAgents.{Claude, Request, TmuxStatus, Turn}

  test "a late indicator shows permission and follows subsequent states", ctx do
    agent = start_fake(ctx, permission_requests: :ask)
    %{pane: pane} = wait_status(agent, :ready)
    configure_border(pane)

    :ok = TmexAgents.subscribe(agent)
    assert {:ok, turn} = TmexAgents.send(agent, "permission hold")

    assert_receive {:tmex_agents, ^agent,
                    %TmexAgents.Event{type: :request, data: %{request: %Request{} = request}}},
                   10_000

    indicator = start_supervised!({TmuxStatus, agent})
    assert {:error, {:already_started, ^indicator}} = TmuxStatus.start_link(agent)
    assert read_format(pane, "\#{E:pane-border-format}") == "Waiting for permission"

    assert :ok = TmexAgents.respond(agent, request.id, :deny)
    wait_for_label(pane, "Working")
    File.touch!(Path.join(ctx.work, ".fake-claude-finish-permission"))
    assert {:ok, %Turn{status: :completed}} = TmexAgents.await(turn, timeout: 10_000)
    wait_for_label(pane, "Ready")

    assert {:ok, _} = Tmex.Wait.until(pane, &(Claude.classify(&1) == :ready), escapes: true)
    assert {:ok, next} = TmexAgents.send(agent, "sleep 2")
    wait_for_label(pane, "Working")
    assert {:ok, %Turn{status: :completed}} = TmexAgents.await(next, timeout: 10_000)
    wait_for_label(pane, "Ready")

    assert :ok = GenServer.stop(indicator)
    assert read_format(pane, "\#{@tmex_agent_status}:\#{@tmex_agent_status_pid}") == ":"
  end

  test "a respawned process does not inherit the displayed label", ctx do
    agent = start_fake(ctx)
    %{pane: pane} = wait_status(agent, :ready)
    configure_border(pane)
    indicator = start_supervised!({TmuxStatus, agent})
    assert read_format(pane, "\#{E:pane-border-format}") == "Ready"

    assert {:ok, _} =
             Cmd.run(pane, [
               ["respawn-pane", "-k", "-t", pane.id, "--", "sleep", "30"],
               ["select-pane", "-t", pane.id, "-T", "Replacement"]
             ])

    assert read_format(pane, "\#{E:pane-border-format}") == "Replacement"
    assert :ok = GenServer.stop(indicator)
    assert read_format(pane, "\#{@tmex_agent_status}") == "Ready"
  end

  defp configure_border(pane) do
    assert {:ok, _} =
             Cmd.run(pane, [
               ["set-option", "-w", "-t", pane.id, "pane-border-status", "top"],
               [
                 "set-option",
                 "-p",
                 "-t",
                 pane.id,
                 "pane-border-format",
                 TmuxStatus.pane_border_format()
               ]
             ])
  end

  defp read_format(pane, format) do
    assert {:ok, output} = Cmd.run(pane, [["display-message", "-p", "-t", pane.id, format]])
    String.trim_trailing(output, "\n")
  end

  defp wait_for_label(pane, expected, tries \\ 100) do
    actual = read_format(pane, "\#{E:pane-border-format}")

    if actual != expected and tries > 0 do
      Process.sleep(30)
      wait_for_label(pane, expected, tries - 1)
    else
      assert actual == expected
    end
  end
end
