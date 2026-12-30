defmodule TmexAgents.CodexLaunchTest do
  use ExUnit.Case, async: true

  alias TmexAgents.Codex

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "tmex-agents-codex-launch-" <> Base.encode16(:crypto.strong_rand_bytes(4))
      )

    work = Path.join(root, "repo")
    File.mkdir_p!(work)
    on_exit(fn -> File.rm_rf(root) end)

    bridge = %{
      socket: Path.join(root, "b.sock"),
      token: "tok",
      client: ["/bin/escript", "/x/hook client.escript"],
      dir: root
    }

    %{root: root, work: work, home: Path.join(root, "home"), bridge: bridge}
  end

  defp launch(ctx, opts) do
    Codex.launch(
      opts ++ [cwd: ctx.work, codex_home: ctx.home, command: ["/bin/echo"], check_version: false],
      ctx.bridge
    )
  end

  defp after_flag(argv, flag), do: argv |> Enum.drop_while(&(&1 != flag)) |> Enum.at(1)

  test "argv: no hook trust bypass, sandbox, approval policy, model, effort, prompt after --",
       ctx do
    {:ok, l} = launch(ctx, model: "m1", effort: :low, prompt: "-dash first")
    argv = l.argv

    assert hd(argv) == "/bin/echo"
    assert "--no-alt-screen" in argv
    refute "--dangerously-bypass-hook-trust" in argv
    assert after_flag(argv, "-C") == ctx.work
    assert after_flag(argv, "-s") == "read-only"
    assert after_flag(argv, "-a") == "never"
    assert after_flag(argv, "-m") == "m1"
    assert ~s(model_reasoning_effort="low") in argv
    assert Enum.take(argv, -2) == ["--", "-dash first"]
    assert l.session_id == nil
  end

  test "permission_requests: :ask runs on-request", ctx do
    {:ok, l} = launch(ctx, permission_requests: :ask, sandbox: "workspace-write")
    assert after_flag(l.argv, "-a") == "on-request"
    assert after_flag(l.argv, "-s") == "workspace-write"
  end

  test "resume puts resume <id> right after the command", ctx do
    {:ok, l} = launch(ctx, resume: "abc-123")
    assert ["/bin/echo", "resume", "abc-123" | _] = l.argv
    assert l.session_id == "abc-123"
  end

  test "env sets CODEX_HOME and the hook bridge, and does not unset CODEX_HOME", ctx do
    {:ok, l} = launch(ctx, [])
    {:ok, real_home} = TmexAgents.Claude.realpath(ctx.home)
    assert l.env["CODEX_HOME"] == real_home
    assert l.env["TMEX_AGENTS_HOOK_SOCK"] == ctx.bridge.socket
    assert l.env["TMEX_AGENTS_HOOK_TOKEN"] == "tok"
    refute "CODEX_HOME" in l.unset
  end

  test "refuses ~/.codex as the home", ctx do
    assert {:error, {:refused_codex_home, _}} = launch(ctx, codex_home: "~/.codex")
  end

  test "missing cwd is an error", ctx do
    assert {:error, {:no_such_dir, _}} = launch(ctx, cwd: Path.join(ctx.root, "nope"))
  end

  test "mcp_servers become -c overrides" do
    args =
      Codex.mcp_args(%{
        "bank" => %{"command" => "python3", "args" => ["c.py", "mcp"], "env" => %{"T" => "x"}}
      })

    assert ~s(mcp_servers.bank.command="python3") in args
    assert ~s(mcp_servers.bank.args=["c.py","mcp"]) in args
    assert ~s(mcp_servers.bank.env={T="x"}) in args
  end

  test "trust is preseeded once for the realpath and other config is kept", ctx do
    File.mkdir_p!(ctx.home)
    File.write!(Path.join(ctx.home, "config.toml"), "model = \"x\"")
    {:ok, l} = launch(ctx, [])
    {:ok, _} = launch(ctx, [])

    toml = File.read!(Path.join(ctx.home, "config.toml"))
    assert String.starts_with?(toml, "model = \"x\"\n")
    header = ~s([projects.#{JSON.encode!(l.realpath)}])
    assert length(String.split(toml, header)) == 2
    assert toml =~ ~s(trust_level = "trusted")
  end

  test "trust: :dialog writes no folder trust", ctx do
    {:ok, _} = launch(ctx, trust: :dialog)
    refute File.read!(Path.join(ctx.home, "config.toml")) =~ "[projects."
  end

  test "an existing project table in another spelling is left alone", ctx do
    File.mkdir_p!(ctx.home)
    {:ok, real} = TmexAgents.Claude.realpath(ctx.work)
    toml = ~s([projects . "#{real}"]\ntrust_level = "untrusted"\n)
    File.write!(Path.join(ctx.home, "config.toml"), toml)
    {:ok, _} = launch(ctx, [])
    got = File.read!(Path.join(ctx.home, "config.toml"))
    assert String.starts_with?(got, toml)
    refute got =~ ~s([projects."#{real}"])
  end

  test "a commented-out project header does not count as trust", ctx do
    File.mkdir_p!(ctx.home)
    {:ok, real} = TmexAgents.Claude.realpath(ctx.work)
    File.write!(Path.join(ctx.home, "config.toml"), ~s(# [projects."#{real}"]\n))
    {:ok, _} = launch(ctx, [])
    assert File.read!(Path.join(ctx.home, "config.toml")) =~ ~s(\n[projects."#{real}"]\n)
  end

  test "caller env cannot override CODEX_HOME or the bridge", ctx do
    {:ok, l} =
      launch(ctx,
        env: %{"CODEX_HOME" => "/elsewhere", "TMEX_AGENTS_HOOK_TOKEN" => "x", "A" => "1"}
      )

    {:ok, real_home} = TmexAgents.Claude.realpath(ctx.home)
    assert l.env["CODEX_HOME"] == real_home
    assert l.env["TMEX_AGENTS_HOOK_TOKEN"] == "tok"
    assert l.env["A"] == "1"
  end

  test "a symlink to ~/.codex is refused", ctx do
    link = Path.join(ctx.root, "link-home")
    File.ln_s!(Path.expand("~/.codex"), link)
    assert {:error, {:refused_codex_home, _}} = launch(ctx, codex_home: link)
  end

  test "hook trust: only this handler's hooks are trusted, with Codex's hash", ctx do
    File.mkdir_p!(ctx.home)
    mine = %{"hooks" => [%{"type" => "command", "command" => "echo mine", "timeout" => 30}]}

    File.write!(
      Path.join(ctx.home, "hooks.json"),
      JSON.encode!(%{"hooks" => %{"SessionStart" => [mine]}})
    )

    {:ok, _} = launch(ctx, [])
    {:ok, real_home} = TmexAgents.Claude.realpath(ctx.home)
    file = Path.join(real_home, "hooks.json")
    toml = File.read!(Path.join(ctx.home, "config.toml"))

    # The user's hook stays at index 0 and untrusted; ours follow it.
    refute toml =~ ~s([hooks.state."#{file}:session_start:0:0"])

    for key <- ~w(session_start:1:0 user_prompt_submit:0:0 permission_request:0:0) do
      assert toml =~ ~s([hooks.state."#{file}:#{key}"]\ntrusted_hash = "sha256:)
    end

    # Relaunching changes nothing.
    {:ok, _} = launch(ctx, [])
    assert File.read!(Path.join(ctx.home, "config.toml")) == toml
  end

  test "hook_hash matches Codex's normalized identity hash" do
    assert Codex.hook_hash("session_start", "SessionStart", nil, %{
             "type" => "command",
             "command" => "echo x",
             "timeout" => 30
           }) == "sha256:83e47b7bef24639225a1f5729291784f8d2725af1dc9fb19ea754f883039ae8c"

    assert Codex.hook_hash("permission_request", "PermissionRequest", "Bash", %{
             "type" => "command",
             "command" => "echo y"
           }) == "sha256:88d50b16b3516dca86d7ef20bcd7dc36039ab870a38c17eeb485b23cc8c5ed10"
  end

  test "a changed hook gets its trusted_hash replaced, not duplicated", ctx do
    {:ok, _} = launch(ctx, [])
    config = Path.join(ctx.home, "config.toml")
    old = File.read!(config)
    [_, hash] = Regex.run(~r/permission_request:0:0"\]\ntrusted_hash = "([^"]+)"/, old)
    File.write!(config, String.replace(old, hash, "sha256:stale"))

    {:ok, _} = launch(ctx, [])
    new = File.read!(config)
    assert new == old
  end

  test "rewritten files keep a private mode", ctx do
    File.mkdir_p!(ctx.home)
    hooks = Path.join(ctx.home, "hooks.json")
    File.write!(hooks, "{}")
    File.chmod!(hooks, 0o600)
    {:ok, _} = launch(ctx, [])
    assert Bitwise.band(File.stat!(hooks).mode, 0o777) == 0o600
  end

  test "hooks are env-gated, keep other entries, and are not duplicated", ctx do
    File.mkdir_p!(ctx.home)
    other = %{"hooks" => [%{"type" => "command", "command" => "echo mine"}]}

    File.write!(
      Path.join(ctx.home, "hooks.json"),
      JSON.encode!(%{"hooks" => %{"Stop" => [other]}})
    )

    {:ok, _} = launch(ctx, [])
    {:ok, _} = launch(ctx, [])

    hooks =
      Path.join(ctx.home, "hooks.json") |> File.read!() |> JSON.decode!() |> Map.get("hooks")

    for ev <- ~w(SessionStart UserPromptSubmit PermissionRequest) do
      ours = Enum.filter(hooks[ev], &(JSON.encode!(&1) =~ "tmex_agents-codex"))
      assert [%{"hooks" => [%{"command" => cmd}]}] = ours
      assert cmd =~ ~s([ -n "$TMEX_AGENTS_HOOK_TOKEN" ] || exit 0)
      assert cmd =~ ev
    end

    assert other in hooks["Stop"]
    refute Enum.any?(hooks["Stop"], &(JSON.encode!(&1) =~ "tmex_agents-codex"))
  end

  test "an older Stop entry of this handler is removed", ctx do
    File.mkdir_p!(ctx.home)

    old = %{
      "hooks" => [%{"type" => "command", "command" => ": tmex_agents-codex; exec x Stop"}]
    }

    File.write!(Path.join(ctx.home, "hooks.json"), JSON.encode!(%{"hooks" => %{"Stop" => [old]}}))
    {:ok, _} = launch(ctx, [])

    hooks =
      Path.join(ctx.home, "hooks.json") |> File.read!() |> JSON.decode!() |> Map.get("hooks")

    refute Map.has_key?(hooks, "Stop")
  end

  test "edited-input approvals are refused for Codex" do
    assert {:error, {:unsupported_decision, _}} = Codex.answer_request(nil, {:allow, %{"a" => 1}})
    assert {:hook, _} = Codex.answer_request(%TmexAgents.Request{}, :allow_once)
  end

  test "a hooks.json that does not parse is left alone", ctx do
    File.mkdir_p!(ctx.home)
    File.write!(Path.join(ctx.home, "hooks.json"), "{\"hooks\": {},}")
    assert {:error, {:bad_hooks_json, _}} = launch(ctx, [])
    assert File.read!(Path.join(ctx.home, "hooks.json")) == "{\"hooks\": {},}"
  end
end
