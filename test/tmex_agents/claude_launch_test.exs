defmodule TmexAgents.ClaudeLaunchTest do
  use ExUnit.Case, async: true

  alias TmexAgents.{Claude, Request}

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "tmex-agents-launch-" <> Base.encode16(:crypto.strong_rand_bytes(4))
      )

    work = Path.join(root, "my_repo.x")
    File.mkdir_p!(work)
    on_exit(fn -> File.rm_rf(root) end)

    bridge = %{
      socket: Path.join(root, "b.sock"),
      token: "tok",
      client: ["/bin/escript", "/x/hook client.escript"],
      dir: root
    }

    %{root: root, work: work, bridge: bridge}
  end

  defp launch(ctx, opts) do
    Claude.launch(
      [
        cwd: ctx.work,
        config_dir: Path.join(ctx.root, "cfg"),
        command: ["/bin/echo"],
        check_version: false
      ] ++ opts,
      ctx.bridge
    )
  end

  test "argv: session id, isolation flags, strict permissions, prompt after --", ctx do
    {:ok, l} =
      launch(ctx,
        model: "haiku",
        allowed_tools: ["Read", "Bash(git status:*)"],
        prompt: "-starts with dash"
      )

    argv = l.argv

    assert hd(argv) == "/bin/echo"
    assert ["--session-id", id | _] = tl(argv)
    assert id == l.session_id

    assert Regex.match?(
             ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/,
             id
           )

    assert "--setting-sources=" in argv
    assert "--strict-mcp-config" in argv

    assert ["--permission-mode", "dontAsk"] ==
             Enum.drop_while(argv, &(&1 != "--permission-mode")) |> Enum.take(2)

    assert "--allowedTools=Bash(git status:*)" in argv
    assert Enum.take(argv, -2) == ["--", "-starts with dash"]
  end

  test "resume does not put the optional prompt in argv", ctx do
    id = "11111111-2222-4333-8444-555555555555"
    assert {:ok, %{argv: [_, "--resume", ^id | args]}} = launch(ctx, resume: id, prompt: "later")
    refute "--" in args
    refute "later" in args
  end

  test "mcp_servers: passed as the --mcp-config JSON, none by default", ctx do
    {:ok, l} = launch(ctx, [])
    assert after_flag(l.argv, "--mcp-config") |> JSON.decode!() == %{"mcpServers" => %{}}

    srv = %{"command" => "python3", "args" => ["c.py", "mcp"], "env" => %{"T" => "x"}}
    {:ok, l} = launch(ctx, mcp_servers: %{"bank" => srv})

    assert after_flag(l.argv, "--mcp-config") |> JSON.decode!() ==
             %{"mcpServers" => %{"bank" => srv}}

    assert "--strict-mcp-config" in l.argv
  end

  defp after_flag(argv, flag), do: argv |> Enum.drop_while(&(&1 != flag)) |> Enum.at(1)

  test "permission_requests: :ask uses default mode and wires PermissionRequest", ctx do
    {:ok, l} = launch(ctx, permission_requests: :ask)

    assert ["--permission-mode", "default"] ==
             Enum.drop_while(l.argv, &(&1 != "--permission-mode")) |> Enum.take(2)

    settings = Path.join(ctx.root, "settings.json") |> File.read!() |> JSON.decode!()

    assert %{"PermissionRequest" => [%{"hooks" => [%{"timeout" => 600, "command" => cmd}]}]} =
             settings["hooks"]

    assert cmd =~ "'/x/hook client.escript'"
    assert cmd =~ "'tok' 'PermissionRequest'"
  end

  test "strict default does not register PermissionRequest", ctx do
    {:ok, _} = launch(ctx, [])
    settings = Path.join(ctx.root, "settings.json") |> File.read!() |> JSON.decode!()
    refute Map.has_key?(settings["hooks"], "PermissionRequest")
    assert Map.has_key?(settings["hooks"], "Stop")
  end

  test "caller hooks are kept next to ours", ctx do
    extra = %{
      "hooks" => %{"Stop" => [%{"hooks" => [%{"type" => "command", "command" => "true"}]}]}
    }

    {:ok, _} = launch(ctx, settings: extra)
    settings = Path.join(ctx.root, "settings.json") |> File.read!() |> JSON.decode!()
    assert length(settings["hooks"]["Stop"]) == 2
  end

  test "env sets the private config dir and turns off auto-update", ctx do
    {:ok, l} = launch(ctx, env: %{"ANTHROPIC_API_KEY" => "test-key"})
    assert l.env["CLAUDE_CONFIG_DIR"] == Path.join(ctx.root, "cfg")
    assert l.env["DISABLE_AUTOUPDATER"] == "1"
    assert l.env["ANTHROPIC_API_KEY"] == "test-key"
    assert "CLAUDECODE" in l.unset
    assert "TMUX" in l.unset
    refute "TMUX_PANE" in l.unset
    refute "CLAUDE_CONFIG_DIR" in l.unset
  end

  test "session file uses the realpath slug (C1)", ctx do
    {:ok, l} = launch(ctx, session_id: "11111111-2222-4333-8444-555555555555")
    {:ok, real} = Claude.realpath(ctx.work)

    assert l.session_file ==
             Path.join([
               ctx.root,
               "cfg",
               "projects",
               Claude.slug(real),
               "11111111-2222-4333-8444-555555555555.jsonl"
             ])

    assert Claude.slug("/a/my_repo.x") == "-a-my-repo-x"
  end

  test "preseed merges onboarding and trust, keeping other keys", ctx do
    cfg = Path.join(ctx.root, "cfg")
    File.mkdir_p!(cfg)
    File.write!(Path.join(cfg, ".claude.json"), JSON.encode!(%{"keep" => 1, "theme" => "light"}))
    {:ok, l} = launch(ctx, [])
    m = Path.join(cfg, ".claude.json") |> File.read!() |> JSON.decode!()
    assert m["keep"] == 1
    assert m["theme"] == "light"
    assert m["hasCompletedOnboarding"] == true
    assert m["projects"][l.realpath]["hasTrustDialogAccepted"] == true
  end

  test "concurrent preseeds into one config directory keep every folder's trust", ctx do
    cfg = Path.join(ctx.root, "cfg")
    File.mkdir_p!(cfg)
    folders = for i <- 1..20, do: "/work/folder-#{i}"

    folders
    |> Enum.map(&Task.async(fn -> Claude.preseed(cfg, &1, :preseed) end))
    |> Enum.each(fn t -> assert Task.await(t) == :ok end)

    m = Path.join(cfg, ".claude.json") |> File.read!() |> JSON.decode!()
    for f <- folders, do: assert(m["projects"][f]["hasTrustDialogAccepted"] == true)
  end

  test "preseed waits for Claude Code's config lock before writing", ctx do
    cfg = Path.join(ctx.root, "cfg")
    lock = Path.join(cfg, ".claude.json.lock")
    File.mkdir_p!(lock)

    task = Task.async(fn -> Claude.preseed(cfg, "/work/locked", :preseed) end)
    Process.sleep(300)
    refute File.exists?(Path.join(cfg, ".claude.json"))

    File.rmdir!(lock)
    assert Task.await(task) == :ok

    m = Path.join(cfg, ".claude.json") |> File.read!() |> JSON.decode!()
    assert m["projects"]["/work/locked"]["hasTrustDialogAccepted"] == true
    refute File.exists?(lock)
  end

  test "preseed breaks a stale Claude Code config lock", ctx do
    cfg = Path.join(ctx.root, "cfg")
    lock = Path.join(cfg, ".claude.json.lock")
    File.mkdir_p!(lock)
    File.touch!(lock, System.os_time(:second) - 60)

    assert Claude.preseed(cfg, "/work/stale", :preseed) == :ok
    m = Path.join(cfg, ".claude.json") |> File.read!() |> JSON.decode!()
    assert m["projects"]["/work/stale"]["hasTrustDialogAccepted"] == true
    refute File.exists?(lock)
  end

  test "trust: :dialog does not write folder trust", ctx do
    {:ok, l} = launch(ctx, trust: :dialog)
    m = Path.join([ctx.root, "cfg", ".claude.json"]) |> File.read!() |> JSON.decode!()
    refute Map.has_key?(m["projects"], l.realpath)
  end

  test "refuses the user's own config directory", ctx do
    assert {:error, {:refused_config_dir, _}} =
             Claude.launch(
               [
                 cwd: ctx.work,
                 config_dir: "~/.claude",
                 command: ["/bin/echo"],
                 check_version: false
               ],
               ctx.bridge
             )
  end

  test "missing cwd and missing program are errors", ctx do
    assert {:error, {:missing_option, :cwd}} = Claude.launch([], ctx.bridge)

    assert {:error, {:not_found, _}} =
             Claude.launch([cwd: ctx.work, command: ["no-such-program-xyz"]], ctx.bridge)
  end

  test "version parsing" do
    assert {:ok, v} = Claude.parse_version("2.1.352 (Claude Code)\n")
    assert Version.match?(v, Claude.versions())
    refute Version.match?(Version.parse!("2.2.0"), Claude.versions())
    assert {:error, _} = Claude.parse_version("codex-cli 0.177.4")
  end

  test "answer_request builds PermissionRequest hook output (C8)" do
    req = %Request{id: "r", tool: "AskUserQuestion", kind: :question, input: %{"questions" => []}}

    assert {:hook,
            %{
              "hookSpecificOutput" => %{
                "hookEventName" => "PermissionRequest",
                "decision" => %{"behavior" => "allow"}
              }
            }} =
             Claude.answer_request(req, :allow_once)

    assert {:hook,
            %{
              "hookSpecificOutput" => %{
                "decision" => %{
                  "behavior" => "allow",
                  "updatedInput" => %{"answers" => %{"Q?" => "A"}, "questions" => []}
                }
              }
            }} =
             Claude.answer_request(req, {:answers, %{"Q?" => "A"}})

    assert {:hook,
            %{"hookSpecificOutput" => %{"decision" => %{"behavior" => "deny", "message" => "no"}}}} =
             Claude.answer_request(req, {:deny, "no"})

    assert {:error, {:bad_decision, :maybe}} = Claude.answer_request(req, :maybe)
  end

  test "request/1 tells questions from permissions" do
    assert %Request{kind: :question} =
             Claude.request(%{"tool_name" => "AskUserQuestion", "tool_input" => %{}})

    assert %Request{kind: :permission, tool: "Write"} =
             Claude.request(%{"tool_name" => "Write", "tool_input" => %{"file_path" => "x"}})
  end
end
