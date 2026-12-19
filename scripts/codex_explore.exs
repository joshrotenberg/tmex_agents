# Exploratory recording for the Codex handler (issue #8). Not a test.
#
#   mix run scripts/codex_explore.exs OUT_DIR
#
# Drives the installed `codex` TUI in a private tmux server and writes, per
# scenario, a screen capture (with escapes) every second, every hook payload
# and the rollout file. Uses CODEX_HOME=~/.local/state/tmex_agents/codex-live
# for logged-in scenarios (its config.toml and hooks.json are backed up and
# restored) and a throwaway CODEX_HOME for the logged-out one. Never touches
# ~/.codex. Never answers a dialog except where a step says so.

alias TmexAgents.Fixture

[out] = System.argv()
out = Path.expand(out)
File.mkdir_p!(out)

live = Path.expand("~/.local/state/tmex_agents/codex-live")
{ver, 0} = System.cmd("codex", ["--version"])
cli = ver |> String.trim() |> String.replace_prefix("codex-cli ", "")
{:ok, server} = Tmex.Server.start_link(mode: :owned, size: {120, 40})
info = Tmex.Server.info(server)

defmodule Rec do
  def hooks_json do
    cmd = ~s(/bin/sh -c 'cat >> "$REC_DIR/hooks.jsonl"; echo >> "$REC_DIR/hooks.jsonl"')

    events =
      ~w(SessionStart SessionEnd UserPromptSubmit PreToolUse PermissionRequest PostToolUse Stop Interrupt PostModelRequest)

    %{
      "hooks" =>
        Map.new(events, fn e ->
          {e, [%{"hooks" => [%{"type" => "command", "command" => cmd, "timeout" => 5}]}]}
        end)
    }
  end

  def capture(pane, dir, name, ctx) do
    case Tmex.capture(pane, escapes: true) do
      {:ok, screen} ->
        Fixture.save(Path.join(dir, name <> ".json"), %Fixture{
          name: name,
          handler: "codex",
          cli_version: ctx.cli,
          tmux_version: ctx.tmux,
          recorded_at: Date.utc_today() |> Date.to_iso8601(),
          note: nil,
          expect: :unknown,
          screen: screen
        })

      other ->
        IO.puts("  capture #{name}: #{inspect(other)}")
    end
  end

  # Capture once a second for `secs` seconds, prefixing names with `tag`.
  def film(pane, dir, tag, secs, ctx) do
    for i <- 1..secs do
      capture(pane, dir, "#{tag}-#{String.pad_leading(to_string(i), 3, "0")}", ctx)
      Process.sleep(1_000)
    end
  end

  def run(ctx, name, home, extra_args, steps) do
    dir = Path.join(ctx.out, name)
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    IO.puts("scenario #{name}")

    argv =
      ["/usr/bin/env", "codex", "-C", work, "--no-alt-screen", "--dangerously-bypass-hook-trust"] ++
        extra_args

    env = %{"CODEX_HOME" => home, "REC_DIR" => dir}
    {:ok, pane} = Tmex.spawn(ctx.info, argv, cwd: work, env: env)

    try do
      steps.(pane, dir, work)
    after
      _ = Tmex.keys(pane, [{:ctrl, ?c}, {:ctrl, ?c}], interval_ms: 300)
      Process.sleep(1_000)
      capture(pane, dir, "zz-after-ctrl-c", ctx)
      _ = Tmex.kill(pane)
      copy_rollout(dir)
    end
  end

  def submit(pane, text) do
    :ok = Tmex.paste(pane, text)
    Process.sleep(800)
    :ok = Tmex.keys(pane, [:enter])
  end

  def copy_rollout(dir) do
    hooks = Path.join(dir, "hooks.jsonl")

    with {:ok, bin} <- File.read(hooks) do
      bin
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn l ->
        case JSON.decode(l) do
          {:ok, %{"transcript_path" => p}} when is_binary(p) -> [p]
          _ -> []
        end
      end)
      |> Enum.uniq()
      |> Enum.with_index()
      |> Enum.each(fn {p, i} -> File.cp(p, Path.join(dir, "rollout-#{i}.jsonl")) end)
    end
  end
end

ctx = %{info: info, cli: cli, tmux: info.version, out: out}

# Back up the live CODEX_HOME files we write.
backup = fn f ->
  p = Path.join(live, f)
  if File.exists?(p), do: File.cp!(p, p <> ".rec-backup")
end

restore = fn f ->
  p = Path.join(live, f)
  b = p <> ".rec-backup"
  if File.exists?(b), do: File.rename!(b, p), else: File.rm(p)
end

Enum.each(["config.toml", "hooks.json"], backup)

try do
  File.write!(Path.join(live, "hooks.json"), JSON.encode!(Rec.hooks_json()))

  # 1. Logged out, fresh home.
  fresh = Path.join(out, "fresh-home")
  File.mkdir_p!(fresh)
  Rec.run(ctx, "logged_out", fresh, [], fn pane, dir, _ -> Rec.film(pane, dir, "s", 8, ctx) end)

  # 2. Logged in, untrusted folder: expect a trust prompt. Do not answer it.
  Rec.run(ctx, "untrusted", live, [], fn pane, dir, _ -> Rec.film(pane, dir, "s", 8, ctx) end)

  # 3+. Logged in, folder trusted via config.toml.
  trusted_run = fn name, args, steps ->
    dir = Path.join(out, name)
    work = Path.join(dir, "work")
    File.mkdir_p!(work)
    {:ok, real} = TmexAgents.Claude.realpath(work)
    cfg = Path.join(live, "config.toml")
    base = if File.exists?(cfg <> ".rec-backup"), do: File.read!(cfg <> ".rec-backup"), else: ""
    File.write!(cfg, base <> "\n[projects.\"#{real}\"]\ntrust_level = \"trusted\"\n")
    Rec.run(ctx, name, live, args, steps)
  end

  trusted_run.("idle_turn", ["-a", "never", "-s", "read-only"], fn pane, dir, _ ->
    Rec.film(pane, dir, "a-idle", 5, ctx)
    :ok = Tmex.paste(pane, "fix the flaky test in lib/foo.ex")
    Process.sleep(800)
    Rec.capture(pane, dir, "b-draft", ctx)
    :ok = Tmex.keys(pane, [{:ctrl, ?u}])
    Process.sleep(300)
    :ok = Tmex.paste(pane, "line one\nline two\nline three")
    Process.sleep(800)
    Rec.capture(pane, dir, "c-draft-multiline", ctx)
    :ok = Tmex.keys(pane, [{:ctrl, ?u}, {:ctrl, ?u}, {:ctrl, ?u}])
    Process.sleep(300)
    Rec.capture(pane, dir, "d-cleared", ctx)
    Rec.submit(pane, "Reply with exactly the word pong and nothing else.")
    Rec.film(pane, dir, "e-turn", 20, ctx)
  end)

  trusted_run.("permission", ["-a", "on-request", "-s", "read-only"], fn pane, dir, _ ->
    Rec.film(pane, dir, "a-idle", 4, ctx)
    Rec.submit(pane, "Run the shell command: touch hello.txt")
    Rec.film(pane, dir, "b-wait", 25, ctx)
    # Decline with Escape; never approve.
    :ok = Tmex.keys(pane, [:escape])
    Rec.film(pane, dir, "c-after-escape", 5, ctx)
  end)

  trusted_run.("interrupted", ["-a", "never", "-s", "read-only"], fn pane, dir, _ ->
    Rec.film(pane, dir, "a-idle", 4, ctx)
    Rec.submit(pane, "Count from 1 to 400, one number per line.")
    Rec.film(pane, dir, "b-busy", 4, ctx)
    :ok = Tmex.keys(pane, [:escape])
    Rec.film(pane, dir, "c-after-escape", 6, ctx)
  end)
after
  Enum.each(["config.toml", "hooks.json"], restore)
  Tmex.Server.stop(server)
end

IO.puts("done: #{out}")
