defmodule Mix.Tasks.TmexAgents.Record do
  @shortdoc "Record Claude Code screen and session fixtures"
  @moduledoc """
  Launch the real Claude Code in a private tmux server with a throwaway
  private config directory, drive it through scenarios, and save each
  screen as a fixture (with the CLI and tmux versions) for `classify/1`
  tests, plus scrubbed session files and hook payloads.

      mix tmex_agents.record [--out test/fixtures/claude] [--only idle,draft]
                             [--auth-dir DIR] [--model haiku]

  Without `--auth-dir` the scenarios need no working login. With it (a
  private config directory you logged into with `CLAUDE_CONFIG_DIR=DIR
  claude auth login`), model scenarios run too: `busy_model`, `permission`,
  `end_turn`, `interrupted`. The auth directory is used as the config
  directory itself, because a copy loses the login (on macOS the
  credential is kept outside the directory, keyed by its path). Its
  sessions and folder trust for the throwaway work directories accumulate
  there.

  Paths, the org name in the sign-in banner and the user name are scrubbed.
  Never uses the user's own `~/.claude` or tmux server.
  """

  use Mix.Task

  alias TmexAgents.{Claude, Fixture}

  @offline ~w(idle draft draft_multiline busy_hook after_turn trust first_run_theme first_run_security fullscreen_upsell)
  @online ~w(busy_model permission end_turn interrupted)

  @impl true
  def run(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        strict: [out: :string, only: :string, auth_dir: :string, model: :string]
      )

    Mix.Task.run("app.start")

    {:ok, v} = Claude.probe_version(["claude"])
    cli = to_string(v)
    {:ok, server} = Tmex.Server.start_link(mode: :owned, size: {120, 40})
    info = Tmex.Server.info(server)

    out = Path.join(opts[:out] || "test/fixtures/claude", cli)

    names =
      if opts[:only],
        do: String.split(opts[:only], ","),
        else: @offline ++ if(opts[:auth_dir], do: @online, else: [])

    ctx = %{
      info: info,
      cli: cli,
      tmux: info.version,
      out: out,
      auth: opts[:auth_dir],
      model: opts[:model] || "haiku"
    }

    for name <- names do
      Mix.shell().info("recording #{name}")

      case scenario(name, ctx) do
        :ok -> :ok
        {:error, reason} -> Mix.shell().error("  #{name}: #{inspect(reason)}")
      end
    end
  end

  ## Scenarios

  defp scenario("idle", ctx),
    do: with_agent(ctx, [], fn a -> wait_save(a, ctx, "idle", :ready) end)

  defp scenario("draft", ctx) do
    with_agent(ctx, [], fn a ->
      with {:ok, _} <- wait_ready(a) do
        text = "fix the flaky test in lib/foo.ex"
        :ok = Tmex.paste(a.pane, text)
        Process.sleep(800)
        save(a, ctx, "draft", {:draft, text})
      end
    end)
  end

  defp scenario("draft_multiline", ctx) do
    with_agent(ctx, [], fn a ->
      with {:ok, _} <- wait_ready(a) do
        :ok = Tmex.paste(a.pane, "line one\nline two\nline three")
        Process.sleep(800)
        save(a, ctx, "draft_multiline", {:draft, "line"}, "multi-line bracketed paste")
      end
    end)
  end

  defp scenario("busy_hook", ctx) do
    slow = %{
      "hooks" => %{
        "UserPromptSubmit" => [%{"hooks" => [%{"type" => "command", "command" => "sleep 8"}]}]
      }
    }

    with_agent(ctx, [settings: slow], fn a ->
      with {:ok, _} <- wait_ready(a) do
        submit(a, "hello there")
        Process.sleep(2_500)
        save(a, ctx, "busy_hook", :busy, "a slow UserPromptSubmit hook keeps the turn busy")
      end
    end)
  end

  defp scenario("after_turn", ctx) do
    with_agent(ctx, [], fn a ->
      with {:ok, _} <- wait_ready(a), do: after_turn(a, ctx)
    end)
  end

  defp scenario("trust", ctx) do
    with_agent(ctx, [trust: :dialog], fn a -> wait_save(a, ctx, "trust", {:dialog, :trust}) end)
  end

  defp scenario("first_run_theme", ctx) do
    with_agent(ctx, [first_run: true], fn a ->
      wait_save(a, ctx, "first_run_theme", {:dialog, :theme})
    end)
  end

  defp scenario("first_run_security", ctx) do
    with_agent(ctx, [first_run: true], fn a ->
      with {:ok, _} <- wait_for(a, &match?({:dialog, :theme, _}, &1)) do
        # Choosing a theme in a throwaway config directory changes nothing else.
        :ok = Tmex.keys(a.pane, [:enter])
        wait_save(a, ctx, "first_run_security", {:dialog, :security_notes})
      end
    end)
  end

  defp scenario("fullscreen_upsell", ctx) do
    with_agent(ctx, [env: %{"CLAUDE_CODE_FORCE_FULLSCREEN_UPSELL" => "1"}], fn a ->
      wait_save(a, ctx, "fullscreen_upsell", {:dialog, :fullscreen_upsell})
    end)
  end

  defp scenario("busy_model", ctx) do
    with_agent(ctx, [], fn a ->
      with {:ok, _} <- wait_ready(a) do
        submit(a, "Count from 1 to 1500, one number per line.")
        # Capture as soon as the screen reads busy; a fast model can finish
        # within a few seconds.
        Process.sleep(1_500)
        wait_save(a, ctx, "busy_model", :busy, 10_000)
      end
    end)
  end

  defp scenario("permission", ctx) do
    with_agent(ctx, [permission_requests: :ask], fn a ->
      with {:ok, _} <- wait_ready(a) do
        submit(a, "Use the Write tool to create a file named hello.txt containing hi.")
        wait_save(a, ctx, "permission", {:dialog, :permission}, 60_000)
      end
    end)
  end

  defp scenario("end_turn", ctx) do
    with_agent(ctx, [], fn a ->
      with {:ok, _} <- wait_ready(a) do
        submit(a, "Reply with exactly the word pong.")
        _ = wait_for(a, &(&1 == :ready), 60_000)
        Process.sleep(1_000)
        save_session(a, ctx, "end_turn")
      end
    end)
  end

  defp scenario("interrupted", ctx) do
    with_agent(ctx, [], fn a ->
      with {:ok, _} <- wait_ready(a) do
        submit(a, "Count from 1 to 500, one number per line.")
        Process.sleep(3_000)
        :ok = Tmex.keys(a.pane, [:escape])
        Process.sleep(3_000)
        save(a, ctx, "interrupted", :ready, "after Escape")
        save_session(a, ctx, "interrupted")
      end
    end)
  end

  defp scenario(other, _), do: {:error, {:unknown_scenario, other}}

  defp after_turn(a, ctx) do
    submit(a, "Reply with exactly the word pong.")
    Process.sleep(8_000)

    save(
      a,
      ctx,
      "after_turn",
      :ready,
      "after a finished or failed turn; dim ghost text in the composer"
    )

    save_session(a, ctx, if(ctx.auth, do: "after_turn", else: "login_expired"))
  end

  ## Agent plumbing (no Agent process: raw launch and pane)

  defp with_agent(ctx, opts, fun) do
    root = Path.join(System.tmp_dir!(), "tmex-agents-rec-" <> rand())
    work = Path.join(root, "work")
    # First-run scenarios overwrite .claude.json, so they never use the auth dir.
    cfg = if(ctx.auth && !opts[:first_run], do: ctx.auth, else: Path.join(root, "cfg"))
    File.mkdir_p!(work)
    File.mkdir_p!(cfg)

    bridge = %{
      socket: Path.join(root, "none.sock"),
      token: "rec",
      client: ["/usr/bin/true"],
      dir: root
    }

    launch_opts =
      [cwd: work, config_dir: cfg, model: ctx.model, check_version: false]
      |> Keyword.merge(Keyword.drop(opts, [:first_run]))

    try do
      {:ok, launch} = Claude.launch(launch_opts, bridge)

      if opts[:first_run] do
        File.write!(Path.join(cfg, ".claude.json"), "{}")
      end

      {:ok, pane} = TmexAgents.Agent.spawn_pane(ctx.info, launch, [])
      a = %{pane: pane, launch: launch, root: root, work: work, cfg: cfg}

      try do
        fun.(a)
      after
        _ = Tmex.keys(pane, [{:ctrl, ?c}, {:ctrl, ?c}], interval_ms: 300)
        Process.sleep(500)
        _ = Tmex.kill(pane)
      end
    after
      File.rm_rf(root)
    end
  end

  defp submit(a, text) do
    :ok = Tmex.paste(a.pane, text)
    {:ok, _} = Tmex.Wait.until(a.pane, &Claude.paste_echo?(&1, text), escapes: true)
    Process.sleep(300)
    :ok = Tmex.keys(a.pane, [:enter])
  end

  defp wait_ready(a), do: wait_for(a, &(&1 == :ready))

  defp wait_for(a, pred, timeout \\ 20_000) do
    case Tmex.Wait.until(a.pane, &pred.(Claude.classify(&1)),
           timeout_ms: timeout,
           interval_ms: 250,
           escapes: true
         ) do
      {:ok, s} ->
        {:ok, s}

      {:error, :timeout, s} ->
        {:error, {:timeout, tail_rows(s, 12)}}

      e ->
        e
    end
  end

  defp tail_rows(screen, n), do: screen |> TmexAgents.Screen.plain_rows() |> Enum.take(-n)

  defp wait_save(a, ctx, name, expect, timeout \\ 20_000) do
    tag = fn
      {:dialog, k} -> &match?({:dialog, ^k, _}, &1)
      other -> &(&1 == other)
    end

    case wait_for(a, tag.(expect), timeout) do
      {:ok, _} ->
        Process.sleep(500)
        save(a, ctx, name, expect)

      {:error, _} = e ->
        # Save what was there anyway, marked unknown, so it can be inspected.
        _ = save(a, ctx, name <> ".unexpected", :unknown, "expected #{inspect(expect)}")
        e
    end
  end

  defp save(a, ctx, name, expect, note \\ nil) do
    {:ok, screen} = Tmex.capture(a.pane, escapes: true)
    screen = %{screen | rows: Enum.map(screen.rows, &scrub(&1, a))}

    Fixture.save(Path.join(ctx.out, name <> ".json"), %Fixture{
      name: name,
      handler: "claude",
      cli_version: ctx.cli,
      tmux_version: ctx.tmux,
      recorded_at: Date.utc_today() |> Date.to_iso8601(),
      note: note,
      expect: expect,
      screen: screen
    })
  end

  # Keep only what the parser reads: the turn's user and assistant rows,
  # with attachment bodies and system text dropped and paths scrubbed.
  defp save_session(a, ctx, name) do
    path = a.launch.session_file

    case File.read(path) do
      {:ok, bin} ->
        lines =
          bin
          |> String.split("\n", trim: true)
          |> Enum.map(&JSON.decode!/1)
          |> Enum.map(&slim/1)
          |> Enum.map(&(&1 |> JSON.encode!() |> scrub(a)))

        dir = Path.join([ctx.out, "sessions"])
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, name <> ".jsonl"), Enum.join(lines, "\n") <> "\n")

      {:error, reason} ->
        {:error, {:no_session_file, reason}}
    end
  end

  defp slim(%{"type" => "attachment"} = r),
    do:
      Map.take(r, ~w(type uuid parentUuid sessionId version isSidechain))
      |> Map.put("attachment", %{"type" => get_in(r, ["attachment", "type"])})

  defp slim(%{"type" => "system"} = r), do: Map.drop(r, ["content"])

  defp slim(%{"type" => t} = r) when t in ["user", "assistant"],
    do: Map.drop(r, ["cwd", "gitBranch", "userType", "entrypoint", "slug"])

  defp slim(%{"type" => t} = r), do: Map.take(r, ["type", "sessionId"]) |> Map.put("type", t)
  defp slim(r), do: r

  @doc false
  def scrub(text, a) do
    real_root = elem(Claude.realpath(a.root), 1)
    user = System.get_env("USER") || "user"

    text
    |> String.replace(real_root, "/tmp/rec")
    |> String.replace(a.root, "/tmp/rec")
    |> String.replace(Claude.slug(real_root), "-tmp-rec")
    |> String.replace(System.user_home!(), "/home/user")
    |> then(&Regex.replace(~r/billed to “[^”]*”/u, &1, "billed to “Example Org”"))
    |> String.replace(user, "user")
  end

  defp rand, do: Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
end
