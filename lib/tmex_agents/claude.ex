defmodule TmexAgents.Claude do
  @moduledoc """
  Handler for the Claude Code TUI.

  ## Launch options

    * `:cwd` (required) - the working directory; must exist.
    * `:model`, `:effort` - passed as `--model` and `--effort`.
    * `:allowed_tools` - list of permission rules (`"Read"`, `"Bash(git status:*)"`),
      one `--allowedTools=<rule>` each.
    * `:disallowed_tools` - list, one `--disallowedTools=<rule>` each.
    * `:permission_requests` - `:deny` (default) runs `--permission-mode dontAsk`,
      so nothing outside the allow list raises a dialog; `:ask` runs
      `--permission-mode default` and surfaces prompts as `TmexAgents.Request`s
      through the PermissionRequest hook.
    * `:permission_mode` - override the mode chosen from `:permission_requests`.
    * `:prompt` - the first prompt. For a new session Claude receives it after
      `--`. For a resume the driver sends it once the session and composer are ready.
    * `:session_id` - a UUID; default: generated. `:resume` - a session id to resume.
    * `:config_dir` - the private `CLAUDE_CONFIG_DIR`. Default:
      `$XDG_STATE_HOME/tmex_agents/claude-live` (else `~/.local/state/tmex_agents/claude-live`).
      Shared by every agent that does not pass one. Never the user's `~/.claude`;
      log in there once with `CLAUDE_CONFIG_DIR=<dir> claude auth login`, or pass
      credentials in `:env`. A separate directory needs its own login.
    * `:trust` - `:preseed` (default) writes onboarding and folder trust for
      `cwd` into the private config; `:dialog` writes onboarding only, so a
      trust dialog blocks the agent until someone answers it.
    * `:env` - extra environment (for example `ANTHROPIC_API_KEY`). Sensitive.
    * `:settings` - extra settings merged into the `--settings` file.
    * `:mcp_servers` - a map of MCP server definitions (name to `command`,
      `args`, `env`) passed with `--strict-mcp-config`; default none.
    * `:command` - the program as a list, default `["claude"]` (tests use a fake).
    * `:check_version` - probe `--version` and refuse versions outside
      `versions/0` (default `true`; `false` skips the probe).
  """

  @behaviour TmexAgents.Handler

  alias TmexAgents.{Event, Request, Screen}

  @versions "~> 2.1.330"

  # Inherited variables that bind a child to an outer session or change
  # where it talks to (C1). Provider selectors are kept.
  @unset_exact ~w(CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID AI_AGENT
                  ANTHROPIC_BASE_URL ANTHROPIC_MODEL CLAUDE_CODE_EFFORT_LEVEL CLAUDE_CONFIG_DIR
                  TMUX __CFBundleIdentifier)
  @keep_prefixes ~w(CLAUDE_CODE_USE_BEDROCK CLAUDE_CODE_USE_VERTEX CLAUDE_CODE_USE_FOUNDRY CLAUDE_CODE_SKIP_)

  @hook_events ~w(SessionStart UserPromptSubmit Stop StopFailure SessionEnd)

  # Claude Code's config lock (proper-lockfile style): a directory next to
  # `.claude.json`, created with mkdir, removed with rmdir, its mtime kept
  # fresh while held.
  @cli_lock_stale_ms 10_000
  @cli_lock_wait_ms 15_000

  ## Launch

  @impl true
  def launch(opts, bridge) do
    with {:ok, cwd} <- fetch_cwd(opts),
         {:ok, real} <- realpath(cwd),
         {:ok, command} <- check_command(opts),
         :ok <- check_version(command, opts),
         {:ok, config_dir} <- config_dir(opts),
         :ok <- preseed(config_dir, real, Keyword.get(opts, :trust, :preseed)),
         {:ok, settings_file} <- write_settings(bridge, opts) do
      session_id = Keyword.get_lazy(opts, :session_id, &uuid4/0)
      resume_id = Keyword.get(opts, :resume)
      sid = resume_id || session_id

      argv =
        command ++
          session_args(resume_id, session_id) ++
          opt_args(opts) ++
          [
            "--setting-sources=",
            "--strict-mcp-config",
            "--mcp-config",
            mcp_config(opts),
            "--settings",
            settings_file
          ] ++ prompt_args(opts, resume_id)

      {:ok,
       %{
         argv: argv,
         env: env(opts, config_dir),
         unset: unset_list(),
         cwd: cwd,
         realpath: real,
         config_dir: config_dir,
         resume?: resume_id != nil,
         session_id: sid,
         session_file: session_file(config_dir, real, sid)
       }}
    end
  end

  defp fetch_cwd(opts) do
    case Keyword.fetch(opts, :cwd) do
      {:ok, cwd} when is_binary(cwd) ->
        if File.dir?(cwd), do: {:ok, Path.expand(cwd)}, else: {:error, {:no_such_dir, cwd}}

      _ ->
        {:error, {:missing_option, :cwd}}
    end
  end

  defp check_command(opts) do
    case Keyword.get(opts, :command, ["claude"]) do
      [prog | rest] when is_binary(prog) -> resolve_command(prog, rest)
      other -> {:error, {:bad_command, other}}
    end
  end

  defp resolve_command(prog, rest) do
    case resolve(prog) do
      nil -> {:error, {:not_found, prog}}
      path -> {:ok, [path | rest]}
    end
  end

  defp resolve(prog) do
    if Path.type(prog) == :absolute,
      do: if(File.exists?(prog), do: prog),
      else: System.find_executable(prog)
  end

  defp check_version(command, opts) do
    if Keyword.get(opts, :check_version, true) do
      with {:ok, v} <- probe_version(command), do: supported_version(v)
    else
      :ok
    end
  end

  defp supported_version(v) do
    if Version.match?(v, @versions),
      do: :ok,
      else: {:error, {:unsupported_version, to_string(v), @versions}}
  end

  @doc """
  Run `<command> --version` with a 5 s limit and parse `2.1.352 (Claude Code)`.
  """
  @spec probe_version([String.t()]) :: {:ok, Version.t()} | {:error, term()}
  def probe_version([prog | args]) do
    task =
      Task.async(fn ->
        System.cmd(prog, args ++ ["--version"],
          stderr_to_stdout: true,
          env: [{"CLAUDECODE", nil}]
        )
      end)

    case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, {out, 0}} -> parse_version(out)
      {:ok, {out, status}} -> {:error, {:version_probe, status, String.slice(out, 0, 200)}}
      nil -> {:error, {:version_probe, :timeout}}
    end
  end

  @doc false
  def parse_version(out) do
    case Regex.run(~r/^(\d+\.\d+\.\d+) \(Claude Code\)\s*$/m, out) do
      [_, v] -> {:ok, Version.parse!(v)}
      _ -> {:error, {:version_probe, :unrecognized, String.slice(out, 0, 200)}}
    end
  end

  defp config_dir(opts) do
    dir = Keyword.get_lazy(opts, :config_dir, &default_config_dir/0) |> Path.expand()
    home_claude = Path.expand("~/.claude")

    if dir == home_claude or dir == Path.expand("~") do
      {:error, {:refused_config_dir, dir}}
    else
      with :ok <- File.mkdir_p(dir), :ok <- File.chmod(dir, 0o700), do: {:ok, dir}
    end
  end

  @doc "The default private config directory."
  @spec default_config_dir() :: Path.t()
  def default_config_dir do
    base = System.get_env("XDG_STATE_HOME") || Path.expand("~/.local/state")
    Path.join([base, "tmex_agents", "claude-live"])
  end

  @doc """
  Merge onboarding (and, with `trust: :preseed`, folder trust for `realpath`)
  into `<config_dir>/.claude.json`, keeping other keys, by an atomic rename.

  Agents that share a config directory preseed under one lock per file, so
  two agents starting at once in different folders both keep their trust.
  The write also holds Claude Code's own lock, the directory
  `<config_dir>/.claude.json.lock`, which the CLI takes around each of its
  read-merge-rename saves; without it a running CLI can rename its copy
  over a preseed it read too early. A lock left behind longer than
  10 seconds is treated as stale and removed.
  """
  @spec preseed(Path.t(), Path.t(), :preseed | :dialog) :: :ok | {:error, term()}
  def preseed(config_dir, realpath, trust) do
    file = Path.join(config_dir, ".claude.json")

    :global.trans({{__MODULE__, :preseed, file}, self()}, fn ->
      with_cli_lock(file, fn -> merge_preseed(file, realpath, trust) end)
    end)
  end

  defp with_cli_lock(file, fun) do
    lock = file <> ".lock"
    deadline = System.monotonic_time(:millisecond) + @cli_lock_wait_ms

    case acquire_cli_lock(lock, deadline, 10) do
      :ok ->
        try do
          fun.()
        after
          _ = File.rmdir(lock)
        end

      {:error, _} = error ->
        error
    end
  end

  defp acquire_cli_lock(lock, deadline, backoff) do
    case File.mkdir(lock) do
      :ok ->
        :ok

      {:error, :eexist} ->
        cond do
          stale_lock?(lock) and File.rmdir(lock) == :ok ->
            acquire_cli_lock(lock, deadline, backoff)

          System.monotonic_time(:millisecond) >= deadline ->
            {:error, {:config_locked, lock}}

          true ->
            Process.sleep(backoff)
            acquire_cli_lock(lock, deadline, min(backoff * 2, 200))
        end

      {:error, reason} ->
        {:error, {:config_lock, lock, reason}}
    end
  end

  defp stale_lock?(lock) do
    case File.stat(lock, time: :posix) do
      {:ok, %{mtime: mtime}} -> System.os_time(:second) - mtime > div(@cli_lock_stale_ms, 1_000)
      _ -> false
    end
  end

  defp merge_preseed(file, realpath, trust) do
    current =
      with {:ok, bin} <- File.read(file),
           {:ok, map} when is_map(map) <- JSON.decode(bin) do
        map
      else
        _ -> %{}
      end

    projects = Map.get(current, "projects", %{})

    projects =
      if trust == :preseed do
        entry =
          projects
          |> Map.get(realpath, %{})
          |> Map.merge(%{
            "hasTrustDialogAccepted" => true,
            "hasCompletedProjectOnboarding" => true
          })

        Map.put(projects, realpath, entry)
      else
        projects
      end

    updated =
      current
      |> Map.put("hasCompletedOnboarding", true)
      |> Map.put_new("theme", "dark")
      |> Map.put("projects", projects)

    if updated == current, do: :ok, else: write_atomic(file, JSON.encode!(updated))
  end

  defp write_atomic(file, data) do
    tmp = file <> ".tmex-" <> Integer.to_string(System.unique_integer([:positive]))

    with :ok <- File.write(tmp, data),
         :ok <- File.chmod(tmp, 0o600) do
      File.rename(tmp, file)
    end
  end

  defp write_settings(bridge, opts) do
    hooks =
      @hook_events
      |> then(fn evs ->
        if Keyword.get(opts, :permission_requests, :deny) == :ask,
          do: evs ++ ["PermissionRequest"],
          else: evs
      end)
      |> Map.new(fn ev ->
        timeout = if ev == "PermissionRequest", do: 600, else: 30
        cmd = Enum.map_join(bridge.client ++ [bridge.socket, bridge.token, ev], " ", &sh_quote/1)
        {ev, [%{"hooks" => [%{"type" => "command", "command" => cmd, "timeout" => timeout}]}]}
      end)

    extra = Keyword.get(opts, :settings, %{})
    # Caller hooks run alongside ours.
    hooks =
      Map.merge(Map.get(extra, "hooks", %{}), hooks, fn _ev, theirs, ours -> theirs ++ ours end)

    settings = Map.put(extra, "hooks", hooks)
    file = Path.join(bridge.dir, "settings.json")

    with :ok <- File.write(file, JSON.encode!(settings)),
         :ok <- File.chmod(file, 0o600),
         do: {:ok, file}
  end

  defp mcp_config(opts) do
    case Keyword.get(opts, :mcp_servers, %{}) do
      servers when is_map(servers) -> JSON.encode!(%{"mcpServers" => servers})
    end
  end

  defp session_args(nil, session_id), do: ["--session-id", session_id]
  defp session_args(resume_id, _session_id), do: ["--resume", resume_id]

  defp opt_args(opts) do
    mode =
      Keyword.get_lazy(opts, :permission_mode, fn ->
        if Keyword.get(opts, :permission_requests, :deny) == :ask, do: "default", else: "dontAsk"
      end)

    flag(opts, :model, "--model") ++
      flag(opts, :effort, "--effort") ++
      ["--permission-mode", to_string(mode)] ++
      Enum.map(Keyword.get(opts, :allowed_tools, []), &("--allowedTools=" <> &1)) ++
      Enum.map(Keyword.get(opts, :disallowed_tools, []), &("--disallowedTools=" <> &1))
  end

  defp flag(opts, key, name) do
    case Keyword.get(opts, key) do
      nil -> []
      v -> [name, to_string(v)]
    end
  end

  defp prompt_args(opts, nil) do
    case Keyword.get(opts, :prompt) do
      nil -> []
      p -> ["--", p]
    end
  end

  defp prompt_args(_opts, _resume_id), do: []

  defp env(opts, config_dir) do
    %{
      "CLAUDE_CONFIG_DIR" => config_dir,
      "DISABLE_AUTOUPDATER" => "1",
      "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC" => "1",
      "CLAUDE_CODE_DISABLE_BACKGROUND_TASKS" => "1",
      "CLAUDE_CODE_DISABLE_AUTO_MEMORY" => "1",
      "TERM" => "xterm-256color"
    }
    |> Map.merge(Map.new(Keyword.get(opts, :env, %{})))
  end

  @doc """
  Variables to unset in the agent's environment: the fixed list from C1 plus
  every inherited `CLAUDE*` variable except provider selectors.
  """
  @spec unset_list() :: [String.t()]
  def unset_list do
    inherited =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "CLAUDE"))
      |> Enum.reject(fn k -> Enum.any?(@keep_prefixes, &String.starts_with?(k, &1)) end)

    Enum.uniq(@unset_exact ++ Enum.sort(inherited)) -- ["CLAUDE_CONFIG_DIR"]
  end

  @doc """
  The session file: `<config_dir>/projects/<slug>/<id>.jsonl`, where the slug
  is the realpath with every non-alphanumeric character replaced by `-` (C1).
  """
  @spec session_file(Path.t(), Path.t(), String.t()) :: Path.t()
  def session_file(config_dir, realpath, id) do
    Path.join([config_dir, "projects", slug(realpath), id <> ".jsonl"])
  end

  @doc "The project slug for a realpath."
  @spec slug(Path.t()) :: String.t()
  def slug(realpath), do: Regex.replace(~r/[^A-Za-z0-9]/, realpath, "-")

  @doc "Resolve symlinks in every component of an absolute path."
  @spec realpath(Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def realpath(path) do
    path |> Path.expand() |> Path.split() |> resolve_parts("/", 0)
  end

  defp resolve_parts(_, _, depth) when depth > 40, do: {:error, :too_many_links}
  defp resolve_parts([], acc, _), do: {:ok, acc}
  defp resolve_parts(["/" | rest], acc, d), do: resolve_parts(rest, acc, d)

  defp resolve_parts([part | rest], acc, d) do
    next = Path.join(acc, part)

    case :file.read_link_all(String.to_charlist(next)) do
      {:ok, target} ->
        target = to_string(target)
        base = if Path.type(target) == :absolute, do: target, else: Path.join(acc, target)
        resolve_parts(Path.split(Path.expand(base)) ++ rest, "/", d + 1)

      {:error, _} ->
        resolve_parts(rest, next, d)
    end
  end

  defp sh_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  defp uuid4 do
    <<a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<u::128>> = <<a::48, 4::4, b::12, 2::2, c::62>>
    hex = u |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(32, "0")

    <<p1::binary-8, p2::binary-4, p3::binary-4, p4::binary-4, p5::binary-12>> = hex
    Enum.join([p1, p2, p3, p4, p5], "-")
  end

  ## Screen

  @spinners ["✳", "✻", "✶", "✢", "✽", "·", "*", "●", "✺"]

  @impl true
  def classify(%Tmex.Screen{rows: raw}) do
    rows = Screen.plain_rows(raw)
    composer = composer_index(rows)

    case dialog(rows, composer) do
      {:dialog, _, _} = d ->
        d

      nil when composer == nil ->
        :unknown

      nil ->
        composer_state(rows, raw, composer)
    end
  end

  # The composer is the lowest row whose first column is ❯, with a rule of
  # box-drawing dashes within two rows above and within two rows below (C4).
  defp composer_index(rows) do
    n = length(rows)
    indexed = Enum.with_index(rows)

    indexed
    |> Enum.reverse()
    |> Enum.find_value(fn {row, i} ->
      if String.starts_with?(row, "❯") and rule_above?(rows, i) and rule_below?(rows, i, n),
        do: i
    end)
  end

  defp rule_above?(rows, i) do
    Enum.any?([i - 1, i - 2], fn j -> j >= 0 and Screen.rule?(Enum.at(rows, j)) end)
  end

  # Below the ❯ row: indented continuation rows of a multi-line draft, then
  # the closing rule.
  defp rule_below?(rows, i, n) do
    rows
    |> Enum.slice((i + 1)..min(i + 40, n - 1)//1)
    |> Enum.drop_while(&(String.starts_with?(&1, "  ") or String.trim(&1) == ""))
    |> List.first()
    |> then(&(&1 != nil and Screen.rule?(&1)))
  end

  defp composer_state(rows, raw, i) do
    footer = rows |> Enum.drop(i + 1) |> Enum.join("\n")
    draft = draft_text(rows, raw, i)

    cond do
      String.contains?(footer, "esc to interrupt") -> :busy
      busy_spinner?(rows, i) -> :busy
      draft == "Press up to edit queued messages" -> :busy
      draft == "" -> :ready
      true -> {:draft, draft}
    end
  end

  # The draft: text between the rule above the composer row and the rule
  # below, without the ❯ marker; empty for a bare row or dim ghost text.
  defp draft_text(rows, raw, i) do
    below =
      rows
      |> Enum.drop(i)
      |> Enum.take_while(&(not Screen.rule?(&1)))

    first_raw = Enum.at(raw, i, "")

    if length(below) == 1 and Screen.dim_after?(first_raw, 2) do
      ""
    else
      below
      |> Enum.map_join("\n", fn row -> row |> String.replace_prefix("❯", "") |> String.trim() end)
      |> String.trim()
    end
  end

  # The newest conversation row above the input box, skipping blanks, ⎿
  # rows, wrapped continuations and the effort footer (C5).
  defp busy_spinner?(rows, i) do
    rows
    |> Enum.take(max(i - 1, 0))
    |> Enum.reverse()
    |> Enum.drop_while(&Screen.rule?/1)
    |> Enum.reject(fn r ->
      t = String.trim(r)

      t == "" or String.starts_with?(t, "⎿") or String.starts_with?(r, "     ") or
        String.contains?(t, "/effort")
    end)
    |> List.first()
    |> spinner_row?()
  end

  defp spinner_row?(nil), do: false

  defp spinner_row?(row) do
    case String.split(row, " ", parts: 2) do
      [glyph, rest] when glyph in @spinners ->
        cond do
          String.contains?(rest, "esc to interrupt") -> true
          String.ends_with?(String.trim(rest), "still running") -> true
          glyph == "●" -> Regex.match?(~r/…\s*\(/u, rest)
          true -> String.contains?(rest, "…") and not String.contains?(rest, "done ")
        end

      _ ->
        false
    end
  end

  # Dialogs count only below the composer, or anywhere when there is none
  # (the lowest recognized block is the live one, D4.8).
  # One ordered table of screen rules; splitting it would hide the precedence.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp dialog(rows, composer) do
    region = if composer, do: Enum.drop(rows, composer + 1), else: rows
    text = Enum.join(region, "\n")
    last = region |> Enum.reverse() |> Enum.find("", &(String.trim(&1) != ""))

    cond do
      String.contains?(text, "Choose the text style") ->
        {:dialog, :theme, %{}}

      String.contains?(text, "Security notes") and
          String.contains?(last, "Press Enter to continue") ->
        {:dialog, :security_notes, %{}}

      String.contains?(text, "Yes, I trust this folder") or
          String.contains?(text, "Do you trust the files in this folder") ->
        {:dialog, :trust, %{selected: selected_row(region)}}

      String.contains?(text, "Try the new fullscreen renderer?") ->
        {:dialog, :fullscreen_upsell, %{selected: selected_row(region)}}

      String.contains?(text, "New MCP server found") ->
        {:dialog, :mcp_server, %{selected: selected_row(region)}}

      String.contains?(text, "Yes, I accept") ->
        {:dialog, :bypass_permissions, %{selected: selected_row(region)}}

      Regex.match?(~r/^\s*MCP server .* requests your input/m, text) ->
        {:dialog, :elicitation, %{}}

      permission?(region) ->
        {:dialog, :permission, %{selected: selected_row(region), title: permission_title(region)}}

      String.contains?(text, "Would you like to proceed?") ->
        {:dialog, :plan_approval, %{selected: selected_row(region)}}

      String.contains?(text, "Install this LSP plugin?") ->
        {:dialog, :lsp_recommendation, %{selected: selected_row(region)}}

      String.contains?(text, "Select login method") or String.contains?(text, "Paste code here") ->
        {:dialog, :login, %{}}

      composer == nil and numbered_choice?(region) ->
        {:dialog, :choice, %{selected: selected_row(region)}}

      true ->
        nil
    end
  end

  defp permission?(region) do
    Enum.any?(region, &Regex.match?(~r/^\s*Do you want to/, &1)) and
      Enum.any?(region, &Regex.match?(~r/^\s*(❯\s*)?1\. Yes/u, &1)) and
      Enum.any?(region, &String.contains?(String.downcase(&1), "esc to cancel"))
  end

  defp permission_title(region) do
    Enum.find_value(region, fn r ->
      t = String.trim(r)
      if String.starts_with?(t, "Do you want to"), do: t
    end)
  end

  defp selected_row(region) do
    Enum.find_value(region, fn r ->
      case Regex.run(~r/^\s*[❯›>]\s*(.+?)\s*$/u, r) do
        [_, label] -> label
        _ -> nil
      end
    end)
  end

  # The numbered-choice fallback (D4): the last marker row is `❯ N.` and
  # another `N.` row is within 5 rows, or the row ends in a key in parens.
  defp numbered_choice?(region) do
    idx =
      region
      |> Enum.with_index()
      |> Enum.reverse()
      |> Enum.find(fn {r, _} -> Regex.match?(~r/^\s*[❯›»⏺•]/u, r) end)

    case idx do
      {row, i} ->
        if Regex.match?(~r/^\s*❯\s*\d+\./u, row) do
          near = Enum.slice(region, max(i - 5, 0), 11) |> List.delete(row)

          Enum.any?(near, &Regex.match?(~r/^\s*\d+\./, &1)) or
            Regex.match?(~r/\([^)]+\)\s*$/, row)
        else
          false
        end

      nil ->
        false
    end
  end

  @impl true
  def paste_echo?(%Tmex.Screen{rows: raw} = screen, sent) do
    rows = Screen.plain_rows(raw)

    case composer_index(rows) do
      nil ->
        false

      i ->
        box = rows |> Enum.drop(i) |> Enum.take_while(&(not Screen.rule?(&1))) |> Enum.join(" ")

        String.contains?(box, "[Pasted text #") or
          String.contains?(squash(box), tail(sent)) or
          (match?({:draft, _}, composer_state(rows, screen.rows, i)) and
             String.contains?(squash(box), squash(String.slice(sent, 0, 24))))
    end
  end

  defp squash(s), do: s |> String.replace(~r/\s+/u, " ") |> String.trim()

  defp tail(sent) do
    s = squash(sent)
    String.slice(s, max(String.length(s) - 24, 0), 24)
  end

  ## Session file

  @interrupt_prefix "[Request interrupted by user"

  @impl true
  def parse_record(line) do
    case JSON.decode(line) do
      {:ok, %{} = r} -> record(r)
      _ -> []
    end
  end

  defp record(%{"isSidechain" => true}), do: []

  defp record(%{"type" => "user", "message" => %{"content" => content}} = r) do
    cond do
      r["isMeta"] || r["isCompactSummary"] || r["isSynthetic"] ->
        []

      is_binary(content) ->
        user_text(content, r)

      is_list(content) ->
        Enum.flat_map(content, &user_block(&1, r))

      true ->
        []
    end
  end

  defp record(%{"type" => "assistant", "message" => %{} = m} = r) do
    # CC writes its own errors as synthetic assistant rows with
    # isApiErrorMessage (C6); other synthetic rows are not answers.
    if m["model"] == "<synthetic>" and r["isApiErrorMessage"] != true do
      []
    else
      assistant(m, r)
    end
  end

  defp record(_), do: []

  defp user_text(text, r) do
    cond do
      String.starts_with?(text, @interrupt_prefix) ->
        [file_event(:interrupted, %{text: text}, r)]

      String.starts_with?(text, "<") ->
        []

      true ->
        [file_event(:prompt, %{text: strip_paste(text)}, r)]
    end
  end

  defp user_block(%{"type" => "text", "text" => t}, r), do: user_text(t, r)

  defp user_block(%{"type" => "tool_result"} = b, r) do
    [file_event(:tool_result, %{id: b["tool_use_id"], error?: b["is_error"] == true}, r)]
  end

  defp user_block(_, _), do: []

  defp assistant(m, r) do
    mid = m["id"]

    blocks =
      Enum.flat_map(List.wrap(m["content"]), fn
        %{"type" => "text", "text" => t} ->
          [file_event(:text, %{text: t, message_id: mid}, r)]

        %{"type" => "tool_use"} = b ->
          [file_event(:tool_use, %{name: b["name"], input: b["input"], id: b["id"]}, r)]

        _ ->
          []
      end)

    stop = m["stop_reason"]

    cond do
      r["isApiErrorMessage"] == true ->
        blocks ++ [file_event(:api_error, %{text: text_of(m), stop_reason: stop}, r)]

      stop == "end_turn" ->
        blocks ++ [file_event(:end_turn, %{message_id: mid, usage: m["usage"]}, r)]

      true ->
        blocks
    end
  end

  defp text_of(m) do
    m["content"]
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"type" => "text", "text" => t} -> [t]
      _ -> []
    end)
    |> Enum.join("\n")
  end

  defp file_event(type, data, r) do
    data =
      data
      |> Map.put(:uuid, r["uuid"])
      |> Map.put(:session_id, r["sessionId"])
      |> Map.put(:version, r["version"])

    Event.new(type, data, source: :file)
  end

  # From 2.1.346: "\n\n<pasted_content id=\"a123\">\n<body>\n</pasted_content id=\"a123\">\n";
  # older: <pasted_content id="1"><body></pasted_content>. Strip only the framing.
  @doc false
  def strip_paste(text) do
    new = ~r/\A\n*<pasted_content id="([0-9a-f]+)">\n(.*)\n<\/pasted_content id="\1">\n?\z/s
    old = ~r/\A<pasted_content id="\d+">(.*)<\/pasted_content>\z/s

    cond do
      m = Regex.run(new, text) -> Enum.at(m, 2)
      m = Regex.run(old, text) -> Enum.at(m, 1)
      true -> text
    end
  end

  ## Hooks

  @impl true
  def hook_event("SessionStart", p) do
    [
      Event.new(
        :session_start,
        %{
          source: p["source"],
          session_id: p["session_id"],
          transcript_path: p["transcript_path"],
          model: p["model"]
        },
        source: :hook
      )
    ]
  end

  def hook_event("UserPromptSubmit", p) do
    [
      Event.new(:prompt_submitted, %{text: p["prompt"], session_id: p["session_id"]},
        source: :hook
      )
    ]
  end

  def hook_event("Stop", p) do
    [
      Event.new(:stop, %{text: p["last_assistant_message"], session_id: p["session_id"]},
        source: :hook
      )
    ]
  end

  def hook_event("StopFailure", p) do
    [
      Event.new(
        :stop_failure,
        %{error: p["error"], message: p["last_assistant_message"], session_id: p["session_id"]},
        source: :hook
      )
    ]
  end

  def hook_event("SessionEnd", p) do
    [Event.new(:session_end, %{reason: p["reason"], session_id: p["session_id"]}, source: :hook)]
  end

  def hook_event("PermissionRequest", p) do
    [Event.new(:permission_request, %{payload: p}, source: :hook)]
  end

  def hook_event(other, p), do: [Event.new(:hook, %{name: other, payload: p}, source: :hook)]

  @impl true
  def request(p) do
    tool = p["tool_name"]

    %Request{
      kind: if(tool == "AskUserQuestion", do: :question, else: :permission),
      tool: tool,
      input: p["tool_input"] || %{},
      raw: p
    }
  end

  @impl true
  def answer_request(%Request{} = req, decision) do
    case decision(req, decision) do
      {:ok, d} ->
        {:hook,
         %{"hookSpecificOutput" => %{"hookEventName" => "PermissionRequest", "decision" => d}}}

      e ->
        e
    end
  end

  defp decision(_req, d) when d in [:allow, :allow_once], do: {:ok, %{"behavior" => "allow"}}

  defp decision(_req, {:allow, input}) when is_map(input),
    do: {:ok, %{"behavior" => "allow", "updatedInput" => input}}

  defp decision(req, {:answers, answers}) when is_map(answers),
    do: {:ok, %{"behavior" => "allow", "updatedInput" => Map.put(req.input, "answers", answers)}}

  defp decision(_req, :deny), do: {:ok, %{"behavior" => "deny", "message" => "Denied."}}

  defp decision(_req, {:deny, msg}) when is_binary(msg),
    do: {:ok, %{"behavior" => "deny", "message" => msg}}

  defp decision(_req, other), do: {:error, {:bad_decision, other}}

  @impl true
  def keys(:interrupt), do: [:escape]
  def keys(:stop), do: [{:ctrl, ?c}, {:ctrl, ?c}]

  @impl true
  def capabilities do
    %{
      session_id: :chosen,
      first_prompt_argv: true,
      hooks: @hook_events ++ ["PermissionRequest"],
      mid_turn_input: :folded,
      interrupt_stops_command: true
    }
  end

  @impl true
  def versions, do: @versions
end
