defmodule TmexAgents.Codex do
  @moduledoc """
  Handler for the Codex CLI TUI.

  ## Launch options

    * `:cwd` (required) - the working directory; must exist.
    * `:model`, `:effort` - `-m` and `-c model_reasoning_effort=...`.
    * `:sandbox` - `read-only` (default), `workspace-write` or `danger-full-access`.
    * `:permission_requests` - `:deny` (default) runs `-a never`, so nothing
      raises a dialog; `:ask` runs `-a on-request` and surfaces approvals as
      `TmexAgents.Request`s through the PermissionRequest hook.
    * `:prompt` - the first prompt, passed as the positional argument.
    * `:resume` - a session (thread) id to resume with `codex resume <id>`.
    * `:codex_home` - the private `CODEX_HOME`. Default:
      `$XDG_STATE_HOME/tmex_agents/codex-live` (else `~/.local/state/...`).
      Never `~/.codex`. Log in there once with `CODEX_HOME=<dir> codex login`.
    * `:trust` - `:preseed` (default) writes folder trust for `cwd` into
      `<codex_home>/config.toml`; `:dialog` leaves the trust dialog to a person.
    * `:mcp_servers` - a map of MCP server definitions (name to `command`,
      `args`, `env`), passed as `-c mcp_servers.<name>...` overrides.
    * `:config` - extra `-c key=value` overrides, as a list of strings.
    * `:env` - extra environment. Sensitive.
    * `:command` - the program as a list, default `["codex"]`.
    * `:check_version` - probe `--version` (default `true`).

  ## Differences from the Claude handler

    * No session id before the first prompt: Codex assigns it, and the
      `SessionStart` hook (with `transcript_path`) fires on the first prompt,
      not at launch. `capabilities/0` says so with `ready_without_hook: true`,
      so the agent becomes ready on a stable idle screen.
    * Hooks live in `<codex_home>/hooks.json`, shared by every agent in that
      home. The command reads the bridge socket and token from the
      environment (`TMEX_AGENTS_HOOK_SOCK`, `TMEX_AGENTS_HOOK_TOKEN`) and does
      nothing without them, so other Codex runs in the same home are not
      affected. Codex runs a hook only once it is trusted: launch records
      trust for these hooks alone in `<codex_home>/config.toml`
      (`[hooks.state."<file>:<event>:<group>:<index>"] trusted_hash`), the
      same entry Codex writes when a person approves a hook. Other hooks,
      including a repository's own, still wait for that review.
    * Turn end in the rollout file is `event_msg` `task_complete` (or
      `turn_aborted`); an assistant message with `phase: "commentary"` comes
      before tool calls and is not an end (joshrotenberg/context#17).
  """

  @behaviour TmexAgents.Handler

  alias TmexAgents.{Event, Screen}

  @versions "~> 0.179.0"
  # No Stop hook: other Stop hooks can keep a Codex turn going, so turn end
  # comes from the rollout file's task_complete only.
  @hook_events ~w(SessionStart UserPromptSubmit PermissionRequest)
  @unset ~w(CODEX_THREAD_ID CODEX_SANDBOX CODEX_SANDBOX_NETWORK_DISABLED CLAUDECODE TMUX)
  @marker "tmex_agents-codex"

  ## Launch

  @impl true
  def launch(opts, bridge) do
    with {:ok, cwd} <- fetch_cwd(opts),
         {:ok, real} <- TmexAgents.Claude.realpath(cwd),
         {:ok, command} <- check_command(opts),
         :ok <- check_version(command, opts),
         {:ok, home} <- codex_home(opts),
         :ok <- preseed_trust(home, real, Keyword.get(opts, :trust, :preseed)),
         :ok <- ensure_hooks(home, bridge),
         :ok <- trust_hooks(home, @marker) do
      resume = Keyword.get(opts, :resume)

      argv =
        command ++
          if(resume, do: ["resume", resume], else: []) ++
          [
            "--no-alt-screen",
            "-C",
            cwd,
            "-s",
            Keyword.get(opts, :sandbox, "read-only"),
            "-a",
            if(Keyword.get(opts, :permission_requests, :deny) == :ask,
              do: "on-request",
              else: "never"
            )
          ] ++
          flag(opts, :model, "-m") ++
          effort_args(opts) ++
          mcp_args(Keyword.get(opts, :mcp_servers, %{})) ++
          Enum.flat_map(Keyword.get(opts, :config, []), &["-c", &1]) ++
          prompt_args(Keyword.get(opts, :prompt))

      {:ok,
       %{
         argv: argv,
         env: env(opts, home, bridge),
         unset: @unset,
         cwd: cwd,
         realpath: real,
         config_dir: home,
         session_id: resume,
         session_file: resume && rollout_file(home, resume)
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
    case Keyword.get(opts, :command, ["codex"]) do
      [prog | rest] when is_binary(prog) ->
        case resolve(prog) do
          nil -> {:error, {:not_found, prog}}
          path -> {:ok, [path | rest]}
        end

      other ->
        {:error, {:bad_command, other}}
    end
  end

  defp resolve(prog) do
    cond do
      Path.type(prog) != :absolute -> System.find_executable(prog)
      File.exists?(prog) -> prog
      true -> nil
    end
  end

  defp check_version(command, opts) do
    if Keyword.get(opts, :check_version, true), do: supported(command), else: :ok
  end

  defp supported(command) do
    with {:ok, v} <- probe_version(command) do
      if Version.match?(v, @versions),
        do: :ok,
        else: {:error, {:unsupported_version, to_string(v), @versions}}
    end
  end

  @doc "Run `<command> --version` and parse `codex-cli 0.179.0`."
  @spec probe_version([String.t()]) :: {:ok, Version.t()} | {:error, term()}
  def probe_version([prog | args]) do
    task = Task.async(fn -> System.cmd(prog, args ++ ["--version"], stderr_to_stdout: true) end)

    case Task.yield(task, 5_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, {out, 0}} -> parse_version(out)
      {:ok, {out, status}} -> {:error, {:version_probe, status, String.slice(out, 0, 200)}}
      nil -> {:error, {:version_probe, :timeout}}
    end
  end

  @doc false
  def parse_version(out) do
    case Regex.run(~r/codex-cli (\d+\.\d+\.\d+)/, out) do
      [_, v] -> {:ok, Version.parse!(v)}
      _ -> {:error, {:version_probe, :unrecognized, String.slice(out, 0, 200)}}
    end
  end

  # The prompt goes after `--`, so a prompt that starts with a dash is text.
  defp prompt_args(nil), do: []
  defp prompt_args(prompt), do: ["--", prompt]

  # Resolved, so a symlink to ~/.codex is refused too; the resolved path is
  # the one used for CODEX_HOME, config.toml, hooks.json and rollouts.
  defp codex_home(opts) do
    dir = Keyword.get_lazy(opts, :codex_home, &default_codex_home/0) |> Path.expand()

    # Checked before anything is created, so a link to a missing ~/.codex
    # is refused too, then again on the resolved path.
    with :ok <- refuse(link_target(dir), dir),
         :ok <- File.mkdir_p(dir),
         {:ok, real} <- TmexAgents.Claude.realpath(dir),
         :ok <- refuse(real, dir) do
      {:ok, real}
    end
  end

  defp refuse(path, dir),
    do: if(protected?(path), do: {:error, {:refused_codex_home, dir}}, else: :ok)

  defp link_target(dir) do
    case File.read_link(dir) do
      {:ok, target} -> Path.expand(target, Path.dirname(dir))
      _ -> dir
    end
  end

  defp protected?(path),
    do: path in protected_homes() or path in [Path.expand("~/.codex"), Path.expand("~")]

  defp protected_homes do
    for p <- [Path.expand("~/.codex"), Path.expand("~")] do
      case TmexAgents.Claude.realpath(p) do
        {:ok, real} -> real
        _ -> p
      end
    end
  end

  @doc "The default private `CODEX_HOME`."
  @spec default_codex_home() :: Path.t()
  def default_codex_home do
    base = System.get_env("XDG_STATE_HOME") || Path.expand("~/.local/state")
    Path.join([base, "tmex_agents", "codex-live"])
  end

  defp flag(opts, key, name) do
    case Keyword.get(opts, key) do
      nil -> []
      v -> [name, to_string(v)]
    end
  end

  defp effort_args(opts) do
    case Keyword.get(opts, :effort) do
      nil -> []
      e -> ["-c", "model_reasoning_effort=" <> toml(e)]
    end
  end

  @doc false
  def mcp_args(servers) do
    Enum.flat_map(servers, fn {name, srv} ->
      base = "mcp_servers.#{name}."

      ["-c", base <> "command=" <> toml(srv["command"])] ++
        if(srv["args"],
          do: ["-c", base <> "args=[" <> Enum.map_join(srv["args"], ",", &toml/1) <> "]"],
          else: []
        ) ++
        case srv["env"] do
          env when is_map(env) and map_size(env) > 0 ->
            [
              "-c",
              base <>
                "env={" <> Enum.map_join(env, ",", fn {k, v} -> "#{k}=#{toml(v)}" end) <> "}"
            ]

          _ ->
            []
        end
    end)
  end

  defp toml(s), do: JSON.encode!(to_string(s))

  # Caller env first: CODEX_HOME and the bridge variables are the driver's.
  defp env(opts, home, bridge) do
    opts
    |> Keyword.get(:env, %{})
    |> Map.new()
    |> Map.merge(%{
      "CODEX_HOME" => home,
      "TERM" => "xterm-256color",
      "TMEX_AGENTS_HOOK_SOCK" => bridge.socket,
      "TMEX_AGENTS_HOOK_TOKEN" => bridge.token
    })
  end

  @doc """
  Add folder trust for `realpath` to `<home>/config.toml` unless present.
  Appends a `[projects."<path>"]` table; other content is kept.
  """
  @spec preseed_trust(Path.t(), Path.t(), :preseed | :dialog) :: :ok | {:error, term()}
  def preseed_trust(_home, _real, :dialog), do: :ok

  def preseed_trust(home, real, :preseed) do
    file = Path.join(home, "config.toml")

    :global.trans({{__MODULE__, :config, file}, self()}, fn -> add_trust(file, real) end)
  end

  defp add_trust(file, real) do
    current = if File.exists?(file), do: File.read!(file), else: ""

    if project_table?(current, real) do
      :ok
    else
      header = ~s([projects.#{toml(real)}])
      write_private(file, append_table(current, header <> "\ntrust_level = \"trusted\"\n"))
    end
  end

  # A `[projects."<path>"]` header on its own line, in any spacing or quote
  # style TOML allows for it; commented-out headers do not count. An existing
  # table, trusted or not, is left as the user set it.
  defp project_table?(toml, real) do
    q = Regex.escape(real)
    Regex.match?(~r/^[ \t]*\[[ \t]*projects[ \t]*\.[ \t]*("#{q}"|'#{q}')[ \t]*\]/m, toml)
  end

  defp append_table(current, table) do
    sep = if current == "" or String.ends_with?(current, "\n"), do: "", else: "\n"
    current <> sep <> "\n" <> table
  end

  @doc """
  Trust the hooks in `<home>/hooks.json` whose command contains `marker`,
  in `<home>/config.toml`, the way Codex does when a person approves them:
  `trusted_hash` is the SHA-256 of the hook's normalized identity (event,
  matcher, handler) as Codex 0.179.0 computes it. Other hooks are untouched.
  """
  @spec trust_hooks(Path.t(), String.t()) :: :ok | {:error, term()}
  def trust_hooks(home, marker) do
    hooks_file = Path.join(home, "hooks.json")
    config = Path.join(home, "config.toml")

    with {:ok, %{} = doc} <- read_hooks(hooks_file) do
      entries = trusted_entries(hooks_file, Map.get(doc, "hooks", %{}), marker)

      :global.trans({{__MODULE__, :config, config}, self()}, fn -> put_states(config, entries) end)
    end
  end

  defp put_states(config, entries) do
    current = if File.exists?(config), do: File.read!(config), else: ""
    updated = Enum.reduce(entries, current, fn {key, hash}, acc -> put_state(acc, key, hash) end)
    if updated == current, do: :ok, else: write_private(config, updated)
  end

  defp trusted_entries(file, hooks, marker) do
    for {event, groups} <- hooks,
        label = event_label(event),
        label != nil,
        {group, gi} <- Enum.with_index(List.wrap(groups)),
        {handler, hi} <- Enum.with_index(List.wrap(group["hooks"])),
        is_binary(handler["command"]) and String.contains?(handler["command"], marker) do
      {"#{file}:#{label}:#{gi}:#{hi}", hook_hash(label, event, group["matcher"], handler)}
    end
  end

  @event_labels %{
    "SessionStart" => "session_start",
    "UserPromptSubmit" => "user_prompt_submit",
    "PermissionRequest" => "permission_request",
    "Stop" => "stop"
  }

  defp event_label(event), do: Map.get(@event_labels, event)

  @doc false
  # Codex's normalized hook identity: sorted, compact JSON of the event
  # label, the matcher (when set) and the one handler with its timeout filled
  # in and unset options left out.
  def hook_hash(label, event, matcher, handler) do
    default_timeout = if event in ["SessionEnd", "Interrupt"], do: 1, else: 600

    norm =
      %{
        "type" => "command",
        "command" => handler["command"],
        "timeout" => max(handler["timeout"] || default_timeout, 1),
        "async" => handler["async"] == true
      }
      |> maybe_put("statusMessage", handler["statusMessage"])

    identity =
      %{"event_name" => label, "hooks" => [norm]}
      |> maybe_put("matcher", matcher)

    "sha256:" <> Base.encode16(:crypto.hash(:sha256, sorted_json(identity)), case: :lower)
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp sorted_json(%{} = m) do
    inner =
      m
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_join(",", fn {k, v} -> JSON.encode!(k) <> ":" <> sorted_json(v) end)

    "{" <> inner <> "}"
  end

  defp sorted_json(l) when is_list(l), do: "[" <> Enum.map_join(l, ",", &sorted_json/1) <> "]"
  defp sorted_json(v), do: JSON.encode!(v)

  # Set `[hooks.state."<key>"] trusted_hash` (and enabled), replacing the
  # hash of an existing table for the same key.
  defp put_state(toml, key, hash) do
    header = "[hooks.state.#{JSON.encode!(key)}]"
    hash_line = "trusted_hash = #{JSON.encode!(hash)}"

    case String.split(toml, header <> "\n", parts: 2) do
      [_] ->
        append_table(toml, header <> "\n" <> hash_line <> "\nenabled = true\n")

      [before, rest] ->
        rest =
          Regex.replace(
            ~r/\A((?:(?!\[)[^\n]*\n)*?)trusted_hash = "[^"]*"/,
            rest,
            "\\1" <> hash_line,
            global: false
          )

        rest =
          if String.contains?(table_body(rest), "trusted_hash"),
            do: rest,
            else: hash_line <> "\n" <> rest

        before <> header <> "\n" <> rest
    end
  end

  defp table_body(rest), do: rest |> String.split(~r/^\[/m, parts: 2) |> hd()

  @doc """
  Make sure `<home>/hooks.json` has this handler's env-gated hook commands,
  keeping other entries.
  """
  @spec ensure_hooks(Path.t(), map()) :: :ok | {:error, term()}
  def ensure_hooks(home, bridge) do
    file = Path.join(home, "hooks.json")

    :global.trans({{__MODULE__, :hooks, Path.expand(file)}, self()}, fn ->
      put_hooks(file, Enum.map_join(bridge.client, " ", &sh/1))
    end)
  end

  defp put_hooks(file, client) do
    with {:ok, current} <- read_hooks(file) do
      hooks =
        current
        |> Map.get("hooks", %{})
        |> drop_stale()
        |> then(&Enum.reduce(@hook_events, &1, fn ev, acc -> put_hook(acc, ev, client) end))

      updated = Map.put(current, "hooks", hooks)
      if updated == current, do: :ok, else: write_private(file, JSON.encode!(updated))
    end
  end

  # Only a missing file is empty: a hooks.json that does not parse is the
  # user's to fix, not to overwrite.
  defp read_hooks(file) do
    case File.read(file) do
      {:ok, bin} ->
        case JSON.decode(bin) do
          {:ok, %{} = m} -> {:ok, m}
          _ -> {:error, {:bad_hooks_json, file}}
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, {:hooks_json, file, reason}}
    end
  end

  # Replace `file` atomically. The new file is 0600 from before any data is
  # written, then gets the old file's mode, so private content never widens.
  defp write_private(file, data) do
    tmp = file <> ".tmex-" <> Integer.to_string(System.unique_integer([:positive]))

    mode =
      file_mode(file)

    with :ok <- File.touch(tmp),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, data),
         :ok <- File.chmod(tmp, mode) do
      File.rename(tmp, file)
    end
  end

  # This handler's entries for events it no longer hooks (an older Stop).
  defp drop_stale(hooks) do
    hooks
    |> Enum.map(fn {ev, groups} ->
      if ev in @hook_events,
        do: {ev, groups},
        else: {ev, Enum.reject(List.wrap(groups), &String.contains?(JSON.encode!(&1), @marker))}
    end)
    |> Enum.reject(fn {_ev, groups} -> groups == [] end)
    |> Map.new()
  end

  defp put_hook(hooks, ev, client) do
    cmd =
      ~s(: #{@marker}; [ -n "$TMEX_AGENTS_HOOK_TOKEN" ] || exit 0; ) <>
        ~s(exec #{client} "$TMEX_AGENTS_HOOK_SOCK" "$TMEX_AGENTS_HOOK_TOKEN" #{ev})

    timeout = if ev == "PermissionRequest", do: 600, else: 30
    entry = %{"hooks" => [%{"type" => "command", "command" => cmd, "timeout" => timeout}]}
    others = Enum.reject(Map.get(hooks, ev, []), &String.contains?(JSON.encode!(&1), @marker))
    Map.put(hooks, ev, others ++ [entry])
  end

  @doc "The rollout file of a thread, if it exists."
  @spec rollout_file(Path.t(), String.t()) :: Path.t() | nil
  def rollout_file(home, id) do
    Path.join([home, "sessions", "*", "*", "*", "rollout-*-#{id}.jsonl"])
    |> Path.wildcard()
    |> List.first()
  end

  defp sh(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  ## Screen

  @impl true
  def classify(%Tmex.Screen{rows: raw}) do
    rows = Screen.plain_rows(raw)
    composer = composer_index(rows)

    case dialog(rows, composer) do
      {:dialog, _, _} = d -> d
      nil when composer == nil -> :unknown
      nil -> composer_state(rows, raw, composer)
    end
  end

  # The composer: the lowest row starting with › that has a rule row
  # directly above it and a rule within the rows below its draft.
  defp composer_index(rows) do
    n = length(rows)

    rows
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {row, i} ->
      if String.starts_with?(row, "›") and i > 0 and Screen.rule?(Enum.at(rows, i - 1)) and
           rule_below?(rows, i, n),
         do: i
    end)
  end

  defp rule_below?(rows, i, n) do
    rows
    |> Enum.slice((i + 1)..min(i + 40, n - 1)//1)
    |> Enum.drop_while(&(String.starts_with?(&1, "  ") or String.trim(&1) == ""))
    |> List.first()
    |> then(&(&1 != nil and Screen.rule?(&1)))
  end

  defp composer_state(rows, raw, i) do
    above =
      rows
      |> Enum.take(max(i - 1, 0))
      |> Enum.reverse()
      |> Enum.find("", &(String.trim(&1) != ""))

    draft = draft_text(rows, raw, i)

    cond do
      working_row?(above) -> :busy
      draft == "" -> :ready
      true -> {:draft, draft}
    end
  end

  # Codex's status row: "• Working (12s • esc to interrupt)". Transcript text
  # that only mentions "esc to interrupt" does not match.
  defp working_row?(row),
    do: Regex.match?(~r/^\s*\S\s+\S.*\((?:\d+[hms]\s*)+•\s*esc to interrupt\)\s*$/u, row)

  # The placeholder ("Ask Codex to do anything") is drawn dim.
  defp draft_text(rows, raw, i) do
    box = composer_box(rows, i)

    if length(box) == 1 and Screen.dim_after?(Enum.at(raw, i, ""), 2) do
      ""
    else
      box
      |> Enum.map_join("\n", fn row -> row |> String.replace_prefix("›", "") |> String.trim() end)
      |> String.trim()
    end
  end

  # The composer's rows: the prompt row, then rows up to its closing border.
  # The border is a row of only box-drawing dashes, so a draft line holding
  # dashes is not taken for it.
  defp composer_box(rows, i) do
    [Enum.at(rows, i) | rows |> Enum.drop(i + 1) |> Enum.take_while(&(not border?(&1)))]
  end

  defp border?(row), do: Regex.match?(~r/\A\s*─{8,}\s*\z/u, row)

  # Below the composer's closing border: draft text is never a dialog.
  defp dialog(rows, composer) do
    region =
      if composer,
        do: Enum.drop(rows, composer + length(composer_box(rows, composer)) + 1),
        else: rows

    text = Enum.join(region, "\n")

    case dialog_kind(text, composer) do
      nil -> nil
      :login -> {:dialog, :login, %{}}
      kind -> {:dialog, kind, %{selected: selected_row(region)}}
    end
  end

  defp dialog_kind(text, composer) do
    has? = &String.contains?(text, &1)

    cond do
      has?.("Trust this folder?") -> :trust
      permission_text?(has?) -> :permission
      composer == nil and has?.("Press enter to confirm") -> :choice
      has?.("Sign in with ChatGPT") -> :login
      true -> nil
    end
  end

  defp permission_text?(has?) do
    has?.("Would you like to run the following command?") or
      has?.("Would you like to make the following edits?") or
      (has?.("Yes, proceed") and has?.("esc to cancel"))
  end

  defp selected_row(region) do
    Enum.find_value(region, fn r ->
      case Regex.run(~r/^\s*›\s*(\d+\..+?)\s*$/u, r) do
        [_, label] -> label
        _ -> nil
      end
    end)
  end

  @impl true
  def paste_echo?(%Tmex.Screen{rows: raw}, sent) do
    rows = Screen.plain_rows(raw)

    case composer_index(rows) do
      nil ->
        false

      i ->
        box = rows |> composer_box(i) |> Enum.join("")
        s = squash(sent)

        String.contains?(box, "[Pasted Content") or
          String.contains?(squash(box), String.slice(s, max(String.length(s) - 24, 0), 24))
    end
  end

  # Whitespace removed: a soft wrap splits a word across rows, and joining
  # rows must not put a space inside it.
  defp squash(s), do: String.replace(s, ~r/\s+/u, "")

  ## Rollout file

  @impl true
  def parse_record(line) do
    case JSON.decode(line) do
      {:ok, %{"type" => type, "payload" => %{} = p} = r} -> record(type, p, r)
      _ -> []
    end
  end

  defp record(
         "event_msg",
         %{"type" => "item_completed", "item" => %{"type" => "UserMessage"} = item},
         r
       ) do
    text =
      item["content"]
      |> List.wrap()
      |> Enum.flat_map(fn
        %{"type" => "text", "text" => t} -> [t]
        _ -> []
      end)
      |> Enum.join("\n")

    [file_event(:prompt, %{text: text}, r)]
  end

  defp record("response_item", %{"type" => "message", "role" => "assistant"} = p, r) do
    text =
      p["content"]
      |> List.wrap()
      |> Enum.flat_map(fn
        %{"type" => "output_text", "text" => t} -> [t]
        _ -> []
      end)
      |> Enum.join("\n")

    [file_event(:text, %{text: text, message_id: text_key(p), phase: p["phase"]}, r)]
  end

  defp record("response_item", %{"type" => t} = p, r)
       when t in ["function_call", "custom_tool_call", "local_shell_call"] do
    [
      file_event(
        :tool_use,
        %{name: p["name"], input: p["input"] || p["arguments"], id: p["call_id"]},
        r
      )
    ]
  end

  defp record("response_item", %{"type" => t} = p, r)
       when t in ["function_call_output", "custom_tool_call_output"] do
    [file_event(:tool_result, %{id: p["call_id"], error?: false}, r)]
  end

  defp record("event_msg", %{"type" => "task_complete", "error" => err} = p, r) when err != nil do
    [file_event(:api_error, %{text: inspect(err), stop_reason: nil, turn_id: p["turn_id"]}, r)]
  end

  defp record("event_msg", %{"type" => "task_complete"} = p, r) do
    [
      file_event(
        :end_turn,
        %{message_id: p["turn_id"], usage: nil, text: p["last_agent_message"]},
        r
      )
    ]
  end

  defp record("event_msg", %{"type" => "turn_aborted"} = p, r) do
    [file_event(:interrupted, %{text: p["reason"], turn_id: p["turn_id"]}, r)]
  end

  defp record(_, _, _), do: []

  # The final answer is keyed by the turn id, which the end record names, so
  # the turn's result is that text alone. Commentary is still forwarded but
  # under its own key, so it is not joined into the result.
  defp text_key(p) do
    tid = get_in(p, ["internal_chat_message_metadata_passthrough", "turn_id"])

    case p["phase"] do
      "commentary" when is_binary(tid) -> tid <> ":commentary"
      _ -> tid
    end
  end

  defp file_event(type, data, r) do
    Event.new(type, Map.put(data, :timestamp, r["timestamp"]), source: :file)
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

  def hook_event("UserPromptSubmit", p),
    do: [
      Event.new(:prompt_submitted, %{text: p["prompt"], session_id: p["session_id"]},
        source: :hook
      )
    ]

  def hook_event("Stop", p),
    do: [
      Event.new(:stop, %{text: p["last_assistant_message"], session_id: p["session_id"]},
        source: :hook
      )
    ]

  def hook_event(event, p), do: TmexAgents.Claude.hook_event(event, p)

  @impl true
  def request(p), do: TmexAgents.Claude.request(p)

  @impl true
  # Codex fails closed on updatedInput in a PermissionRequest answer: only
  # plain allow and deny are offered.
  def answer_request(_req, {kind, _} = d) when kind in [:allow, :answers],
    do: {:error, {:unsupported_decision, d}}

  def answer_request(req, decision), do: TmexAgents.Claude.answer_request(req, decision)

  @impl true
  def keys(:interrupt), do: [:escape]
  def keys(:stop), do: [{:ctrl, ?c}, {:ctrl, ?c}]

  @impl true
  def capabilities do
    %{
      session_id: :assigned,
      first_prompt_argv: true,
      hooks: @hook_events,
      ready_without_hook: true,
      mid_turn_input: :queued,
      interrupt_stops_command: true
    }
  end

  @impl true
  def versions, do: @versions

  defp file_mode(file) do
    case File.stat(file) do
      {:ok, %{mode: m}} -> Bitwise.band(m, 0o777)
      _ -> 0o600
    end
  end
end
