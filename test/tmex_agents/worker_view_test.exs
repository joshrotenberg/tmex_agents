defmodule TmexAgents.WorkerViewTest do
  use TmexAgents.AgentCase, async: true

  alias TmexAgents.{Event, Request, WorkerView}

  @attach_fixture Path.expand("../support/check_worker_attach.py", __DIR__)

  test "groups fixture workers, shows a pending permission, and attaches to the selected agent",
       ctx do
    checkouts = for project <- ["api", "web"], do: Path.join(ctx.root, project)
    Enum.each(checkouts, &File.mkdir_p!/1)
    [api, web] = checkouts

    build = start_fake(%{ctx | work: api}, session: "api-build")
    reviewer = start_fake(%{ctx | work: api}, permission_requests: :ask, session: "api-review")
    tester = start_fake(%{ctx | work: web}, session: "web-tests")

    wait_status(build, :ready)
    %{pane: pane} = wait_status(reviewer, :ready)
    wait_status(tester, :ready)

    :ok = TmexAgents.subscribe(reviewer)
    assert {:ok, turn} = TmexAgents.send(reviewer, "permission")

    assert_receive {:tmex_agents, ^reviewer,
                    %Event{
                      type: :request,
                      data: %{request: %Request{kind: :permission} = request}
                    }},
                   10_000

    workers = [
      %{project: "Web", name: "Tests", agent: tester},
      %{project: "API", name: "Review", agent: reviewer},
      %{project: "API", name: "Build", agent: build}
    ]

    {:ok, io} = StringIO.open("invalid\nr\n2\n")
    assert {:ok, command} = WorkerView.select(workers, io: io, mode: :watch)
    assert command == TmexAgents.attach_command(reviewer, :watch)
    assert {"", output} = StringIO.contents(io)

    menu = """
    API
      1. Build  [Ready]
      2. Review  [Waiting for permission]
    Web
      3. Tests  [Ready]
    """

    assert length(:binary.matches(output, menu)) == 2
    assert output =~ "Choose one of the listed worker numbers."

    assert {"", 0} =
             System.cmd(
               "python3",
               [@attach_fixture, pane.tmux, pane.socket, pane.session, command],
               stderr_to_stdout: true
             )

    assert :ok = TmexAgents.respond(reviewer, request.id, :deny)
    assert {:ok, %{status: :completed}} = TmexAgents.await(turn, timeout: 10_000)
  end
end
