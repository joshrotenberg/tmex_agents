# tmex_agents design

Status: v0.1 implemented (Claude Code handler), 2026-12-18. The "Implementation notes" section at the end records where v0.1 differs from this draft and the decisions taken. Rules cite "Driving the Claude Code and
Codex TUIs through tmux" (gist e5fe0ddb, 2026-12-17 edition): Part II (D),
Part III (C, Claude Code), Part IV (X, Codex), Part V (R).

## Layers

| Layer | Module(s) | Knows |
| --- | --- | --- |
| tmux | `tmex` | panes, keys, paste, capture, clients, locks |
| Driver | `TmexAgents.Agent` (GenServer per agent), `TmexAgents.Send` | the loop in D1, the send rules in D4 and D5, leases |
| State | `TmexAgents.Hooks` (bridge), `TmexAgents.Follower` (session file) | event plumbing, offsets, receipts |
| Handler | `TmexAgents.Claude`, `TmexAgents.Codex` | one CLI: argv, env, config, screens, file formats |

## Agent process

One `TmexAgents.Agent` per agent, under a `DynamicSupervisor`. It owns:

- the pane handle (`%Tmex.Pane{}`), the handler module and its state;
- the conversation id (Claude: chosen by us with `--session-id`; Codex:
  learned from the first hook or the thread writer lock, X7);
- the session file path and a follower offset;
- the current turn, pending requests, and the keyboard lease.

States: `:starting` → `:ready` ⇄ `:busy` (turn open) → `:stopped`, with
`:blocked` (a dialog or an unknown screen is up) and `:yielded` (a person
holds the keyboard) as side states. Only `:ready` accepts a send.

## Handler behaviour

```elixir
@callback launch(opts) :: %{argv: [String.t()], env: map(), unset: [String.t()], preseed: [{Path.t(), (binary | nil -> binary)}]}
@callback hooks_config(bridge) :: launch_fragment     # how this CLI is told to call the bridge
@callback classify(%Tmex.Screen{}) ::
            :ready | :busy | {:dialog, kind, meta} | {:draft, String.t()} | :unknown
@callback paste_echo?(%Tmex.Screen{}, sent :: String.t()) :: boolean   # draft or placeholder visible
@callback session_ref(agent_info) :: {:ok, ref} | :pending
@callback parse_record(line :: binary) :: [TmexAgents.Event.t()]       # session file → events
@callback hook_event(map) :: [TmexAgents.Event.t()]                    # hook payload → events
@callback answer_request(Request.t(), decision) :: {:hook, map} | {:keys, [Tmex.key()]}
@callback keys(:interrupt | :stop) :: [Tmex.key()]
@callback capabilities() :: map()
@callback versions() :: Version.requirement()
```

`classify/1` is the only screen reader, and its result only gates input.

## State sources

Most reliable first (D3):

| Source | Claude Code | Codex | Gives |
| --- | --- | --- | --- |
| Hooks | `--settings <json>` at launch, no trust step (C8) | `-c hooks.…` at launch; needs trust or a bypass (X8) | delivery (UserPromptSubmit echo), turn end and answer (Stop), requests (PermissionRequest), failures (StopFailure, CC only) |
| Session file | `~/.claude/projects/<slug>/<id>.jsonl`, end = `stop_reason: end_turn` (C6) | `~/.codex/sessions/…/rollout-…-<id>.jsonl`, end = `task_complete` (X6) | prompt, turn start/end, answer, interrupts |
| Process record | `~/.claude/sessions/<PID>.json`: idle, busy, waiting (C7) | thread writer lock: holder only (X7) | liveness; CC permission wait |
| Screen | C5 | X5 | input guard only |

A turn ends at the first of: Stop hook, end record, pane death, stall timeout.
Interrupts and kills fire no hook, so the follower and `pane_dead` must run
too (D3).

### Hook bridge

Hooks are commands the CLI runs. The bridge is a Unix socket owned by the
agent's node (`:gen_tcp` with `{:local, path}`), one per server, 0600 in the
server's private dir. The hook command is a tiny client that writes the
payload plus `TMUX_PANE`, and for PermissionRequest waits for the answer.
Pane id maps the hook to its agent (D3: both CLIs' hooks see `TMUX_PANE`).

Hook client options, to decide: a shipped escript (needs `escript` on PATH,
about 150 ms start), a small static binary shipped like forcola's shim, or a
POSIX `sh` script using a FIFO pair. Starting with the escript is cheapest.

## Sending (D4, D5, T6.4)

Under the per-pane `Tmex.Lock`:

1. Agent state is `:ready`; follower shows no open turn; record file offset.
2. Guard: `classify/1` is `:ready` (no dialog, no draft, composer present),
   no writable person client, pane pid unchanged, not in copy mode, not
   synchronized.
3. `Tmex.paste/3`. Poll every 50 ms up to 5 s for `paste_echo?/2`.
4. Guard again, excluding our own pasted text from the dialog check.
5. `Tmex.keys(pane, [:enter])`.
6. Delivery proof: UserPromptSubmit echo or the prompt record past the
   offset, within 30 s. Without it the outcome is `:indeterminate` and
   tracking stops until restart. Never re-press Enter.

Sends are refused, never queued, while a turn is open (D4). A queue, if
wanted, lives above the agent.

### Slash commands

`command/2` sends text starting with `/` through the same guarded path but as
an untracked send: there is no prompt record to prove it, and some commands
(`/model`, `/effort`) fire no hook (C8). After a command the agent re-reads
the screen, since a command can open a picker or dialog. Commands that open
a picker are a handler capability (`{:picker, kind}` from `classify/1`).

## Requests and dialogs

- Permission prompts and model questions: answered by hook where possible
  (CC PermissionRequest with `updatedInput.answers`, C8), else by arrow keys
  from the selected row plus Enter, never digits (D4, R3).
- Startup dialogs (trust, update, hooks review, onboarding): pre-seed config
  to avoid them (C2, X2), detect them in a loop with an outer limit (D4).
  Trust is accepted only under an explicit `trust: :accept` option.
- Unknown screen or unknown dialog: state `:blocked`, event emitted, nothing
  typed until a person or the caller resolves it.

## People (T10)

- `attach_command(agent, :watch)` gives a read-only attach; watching never
  blocks the driver (sends use `send-keys -c ''`).
- Read-write attach: the driver refuses to type while a writable client is
  attached (T10.3), unless the caller holds a lease.
- Lease states from session-handoff-spike (T10.5): `:programmatic`,
  `:yielding`, `:human`, `:reconciling`. `yield/1` moves to `:human`;
  `reclaim/1` reconciles (re-read file, screen, drafts) before typing again.
  Detaching is not a grant.

## Provider notes (D2)

| | Claude Code | Codex |
| --- | --- | --- |
| Session id | ours, `--session-id` | learned, from hook or writer lock |
| First prompt | argv after `--` | argv after `--` |
| Update prompts off | `DISABLE_AUTOUPDATER=1` | `-c check_for_update_on_startup=false` |
| Screen | alternate screen | `--no-alt-screen` |
| Daemon | none | add `--no-daemon` when `--help` lists it |
| User config | `--setting-sources ""`, `--strict-mcp-config` | cannot be ignored in the TUI |
| Interrupt | Escape; stops the command | Escape; command keeps running |
| Mid-turn input | folded into the turn | steers or replaces the task |
| Second writer | not refused; session forks | refused |

## Testing

- Unit: `classify/1` and `parse_record/1` against recorded fixtures per CLI
  version (`test/fixtures/<handler>/<version>/…`), with the CLI and tmux
  versions in each fixture's header.
- Driver: a fake agent program (prints screens, writes a session file, calls
  hooks) in a real tmux pane, so the loop is tested without a model.
- Live: tagged, opt-in via env, private config dirs, never approve a dialog,
  force-stop that types nothing (T13.4).
- `mix tmex_agents.record` captures screens from a live session into fixtures.

## gen_agent fit

Goal (Josh): gen_agent can use a TUI backend alongside its others. tmex_agents
stays standalone, but its API maps one to one onto `GenAgent.Backend`, so the
adapter (`GenAgent.Backends.Tui`, in gen_agent or its own package) is thin:

| `GenAgent.Backend` | tmex_agents |
| --- | --- |
| `start_session/1` | `TmexAgents.start/3`; the session term holds the agent pid and conversation id |
| `prompt/2` → `{:ok, events, session}` | `send/2` then a stream of `TmexAgents.Event`s for that turn, ending in exactly one terminal event (`:result` or `:error`) |
| `update_session/2` | folds the conversation id from the first hook |
| `resume_session/2` | `start/3` with `resume: id` (`claude --resume`) |
| `terminate_session/1` | `stop/1`; idempotent, never raises |
| `deliver/3` | type while busy is unacknowledged, so `{:error, :unsupported}` in v0.1 |
| `pending_requests/1`, `respond/3` | `pending/1`, `respond/3`; requests live in the agent process, answered at most once |
| `options_schema/0` | handler options, marking permission and env keys sensitive |

Constraints this puts on tmex_agents:

- Every turn ends in one terminal event, including interrupts, pane death and
  stall timeouts.
- Event structs carry enough to build `GenAgent.Event`s without the screen.
- `respond/3` checks and removes a request in one step and returns
  `{:error, :unknown_request}` for anything not pending.

## Decisions (Josh, 2026-12-18, PR #1)

1. Hook client: start with the easiest (an escript), keep the others as
   options if they prove worth it.
2. Claude Code first. Codex follows in a later release.
3. Strict permissions by default: Claude runs with `--permission-mode dontAsk`
   plus an explicit allow list, so nothing raises a dialog. Callers opt in to
   `permission_requests: :ask` to have prompts surfaced as requests.
4. Standalone, designed so a gen_agent backend adapter is thin (above).

## Implementation notes (v0.1, 2026-12-18)

Checked against Claude Code 2.1.352 and tmux 3.8a on macOS.

Differences from the draft above:

- **Hook mapping.** Each agent's hook command carries a random per-agent
  token (`escript priv/hook_client.escript <socket> <token> <event>`), and
  the bridge maps the token to the agent. The client also sends `TMUX_PANE`;
  it is recorded but not required. A token works even where `TMUX_PANE` is
  missing or stale, and a hook from another process cannot pick an agent
  by guessing a pane id.
- **Hook client.** An Erlang source escript, so nothing has to be built. It
  must not use `catch Expr`: OTP 29 prints a deprecation warning to stdout,
  which corrupted the PermissionRequest answer JSON until it was replaced
  by `try`. Startup is about 150 ms per hook.
- **Handler callbacks.** `launch/2` takes the bridge and returns argv, env,
  unset list, session id and file; `hooks_config/1` and `session_ref/1` are
  folded into it. `request/1` builds a `Request` from a PermissionRequest
  payload. `paste_echo?/2` is kept.
- **Send blocks until delivery proof.** `send/2` returns `{:ok, turn}` only
  after the UserPromptSubmit hook or the prompt record (up to 30 s,
  `:delivery_timeout_ms`). Without proof it returns
  `{:error, :indeterminate, :no_delivery_proof}` and the agent is `:blocked`.
- **Clean boundary.** Before a send the follower re-reads the file for up to
  1.5 s if it still shows an open turn, because the Stop hook can arrive
  just before the end record is written.
- **End of turn from the file** waits 400 ms without observed file growth
  after the `end_turn` record unless the Stop hook ends it first (C6).
  Later appends restart the wait. A Stop hook that arrives first can wait up
  to one second for the end record. Both waits use monotonic time.
- **Stall timeout** default 15 minutes without file growth or hooks, not
  counted while a request is pending.
- **`--disable-slash-commands` is not passed**: it removes the slash commands
  and skills that are the reason to drive the TUI. `--setting-sources=` (empty)
  and `--strict-mcp-config` with an empty MCP config are.
- **Environment.** Set: `CLAUDE_CONFIG_DIR` (always a private directory),
  `DISABLE_AUTOUPDATER`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`,
  `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS` (background tasks start host
  turns), `CLAUDE_CODE_DISABLE_AUTO_MEMORY`. Not set:
  `CLAUDE_CODE_DISABLE_CLAUDE_MDS`, so a repo's CLAUDE.md still loads.
  Unset with `env -u`: `TMUX`, `CLAUDECODE` and every inherited `CLAUDE*`
  variable except provider selectors. `TMUX_PANE` is kept.

Observed on 2.1.352 (recorded in `test/fixtures/claude/2.1.352`):

- A private `CLAUDE_CONFIG_DIR` with no login of its own falls back to the
  `ant auth login` profile. Here that profile had expired, so every turn
  ended with `StopFailure` (`invalid_request`, "Login expired") and a
  synthetic assistant row with `isApiErrorMessage: true` and
  `stop_reason: stop_sequence`. The parser now reads synthetic rows when
  they carry `isApiErrorMessage`.
- The folder trust dialog still preselects "No, exit"; its footer is
  lowercase ("enter to confirm · esc to cancel").
- A short single-line paste was recorded as plain text, not wrapped in
  `<pasted_content>` (`promptSource: "typed"`).
- After a failed turn the composer shows a dim placeholder ("Once fixed,
  send a message") whose first cell is drawn inverse (the cursor). Ghost-text
  detection ignores inverse cells.
- A multi-line draft renders as `❯ line one` plus indented continuation
  rows, so the closing rule can be more than two rows below the `❯` row.
- Even with `--setting-sources=`, the session lists built-in skills and agents.
- With a working login (recorded 2026-12-18): the permission dialog sits
  below the transcript with a dashed preview of the file, options
  "1. Yes / 2. Yes, and switch to accept edits ... / 3. No" and a lowercase
  footer "tab to amend · esc to cancel". While the model streams, the
  footer adds "esc to interrupt". After Escape the session file gets a
  `[Request interrupted by user]` row and no `end_turn`; the screen shows
  "Interrupted · What should Claude do instead?" above an empty composer.
- The Stop hook arrives before the end record is in the session file. On
  Stop the agent reads the file first, and if the end record is still
  missing it holds the result for up to 1 s, so the answer's `:text`
  events and usage come before `:result`.
- A copied config directory loses the login: on macOS the credential is
  stored outside the directory, keyed by its path. The recorder therefore
  uses `--auth-dir` as the config directory itself (first-run scenarios
  still use a throwaway directory).

Decided by Josh, 2026-12-18 (the current defaults stand):

1. **Trust default.** `trust: :preseed` stays the default: folder trust for
   `cwd` is written into the private config directory, so the trust dialog
   never shows. `trust: :dialog` is the opt-in for a person to answer it.
2. **Default config directory.** `$XDG_STATE_HOME/tmex_agents/claude-live` is
   shared by agents that do not pass `:config_dir`, the live test and the
   recorder: one login covers all of them. Per-agent directories
   are opt-in through `:config_dir`, and each needs its own login; copying a
   logged-in directory does not carry the login on macOS.
3. **Publishing.** tmex 0.1.0 goes to Hex first (Hex refuses git
   dependencies); then tmex_agents moves to `{:tmex, "~> 0.1"}` and
   publishes.
