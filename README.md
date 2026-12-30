# tmex_agents

Drive agent TUIs (Claude Code first, Codex next) through tmux from Elixir,
with the full interactive feature set, and let a person watch or take over at
any time. Built on [tmex](https://github.com/joshrotenberg/tmex).

Status: v0.1, Claude Code handler only. Checked against Claude Code 2.1.352
and tmux 3.8a. Requires Elixir 1.18+ on OTP 27+, tmux 3.5a+, `escript` on
`PATH` (for the hook client) and `claude` 2.1.330 or later.

## Install

Not on Hex yet: it depends on tmex, which is not published yet. Until both
are, use GitHub:

```elixir
def deps do
  [
    {:tmex_agents, github: "joshrotenberg/tmex_agents"}
  ]
end
```

Once published:

<!-- x-release-please-start-version -->
```elixir
{:tmex_agents, "~> 0.1.0"}
```
<!-- x-release-please-end -->

## Quick start

```elixir
# A private tmux server. :detached outlives the BEAM so a person can attach.
{:ok, server} = Tmex.Server.start_link(mode: :detached, name: :agents)

{:ok, agent} =
  TmexAgents.start(server, TmexAgents.Claude,
    cwd: "/work/repo",
    model: "haiku",
    config_dir: "~/.local/state/tmex_agents/claude-live",  # private; never ~/.claude
    allowed_tools: ["Read", "Grep", "Glob"],
    permission_requests: :ask,                     # default :deny
    prompt: "Read the README and summarize it"   # first turn needs no typing
  )

# Wait for the turn to end; the answer comes from the Stop hook or session file.
{:ok, %TmexAgents.Turn{status: :completed, text: text}} = TmexAgents.await(agent)

# Next turn.
{:ok, turn} = TmexAgents.send(agent, "Now list the open TODOs")
{:ok, %TmexAgents.Turn{}} = TmexAgents.await(turn, timeout: :timer.minutes(10))

# Slash commands, as a person would type them.
:ok = TmexAgents.command(agent, "/compact")

# Requests the agent is waiting on (permission prompts, questions), with
# permission_requests: :ask. The default runs --permission-mode dontAsk.
{:ok, [%TmexAgents.Request{id: id, kind: :permission, tool: "Write"}]} =
  TmexAgents.pending(agent)
:ok = TmexAgents.respond(agent, id, :allow_once)

# Events: {:tmex_agents, agent, %TmexAgents.Event{}} for turn started, text,
# tool use, request raised/resolved, person attached, exited, and exactly one
# terminal :result or :error per turn.
TmexAgents.subscribe(agent)

# Let a person in. The driver stops typing while they hold the keyboard.
TmexAgents.attach_command(agent)            # read-write
TmexAgents.attach_command(agent, :watch)    # read-only
:ok = TmexAgents.yield(agent)               # hand the keyboard over
:ok = TmexAgents.reclaim(agent)             # take it back after reconciling

TmexAgents.interrupt(agent)
TmexAgents.stop(agent)
```

The first time, log in once in the private config directory (it is not your
`~/.claude`), or pass credentials through `env:`:

```sh
CLAUDE_CONFIG_DIR="$HOME/.local/state/tmex_agents/claude-live" claude auth login
```

Defaults:

- **One shared config directory.** Agents that pass no `config_dir:` share
  `$XDG_STATE_HOME/tmex_agents/claude-live` (else `~/.local/state/tmex_agents/claude-live`),
  which holds the login and every session file. Pass `config_dir:` for a
  separate directory; each needs its own login, because copying a logged-in
  directory does not carry the login on macOS.
- **Folder trust is preseeded.** `trust: :preseed` writes trust for `cwd`
  into the private config directory, so the trust dialog never shows. With
  `trust: :dialog` the agent blocks on the dialog until a person answers.

### Resume a Claude conversation

Save the session ID returned by `TmexAgents.info(agent).session_id` while
the original agent is available. Once its pane has stopped, launch a fresh
agent on a private tmux server using the same working directory and private
Claude config directory.

```elixir
{:ok, resumed} =
  TmexAgents.start(new_server, TmexAgents.Claude,
    cwd: "/work/repo",
    config_dir: "~/.local/state/tmex_agents/claude-live",
    resume: session_id
  )
```

Claude loads the saved conversation. The driver's turn history starts
empty. It checks the session ID in Claude's startup hook before reading
new transcript records. A different ID blocks the agent with
`:resume_session_mismatch`. Once its status is `:ready`, use
`TmexAgents.send/2` to submit the next prompt.

You can also pass `prompt:` to `TmexAgents.start/3` with `resume:`. The
driver waits for the matching session ID and a ready composer, then makes
one guarded send. Use `TmexAgents.await(resumed)` for the turn's outcome.

If Claude exits before reporting session startup, the stopped agent's
`TmexAgents.status(resumed).exit` includes `reason: :resume_unconfirmed`
alongside the process exit status. Check the saved ID, working directory
and private config directory before starting another pane.

### Watch agent status

`subscribe_status/1` returns a snapshot and starts listening for changes in
one call. A subscriber joining during a turn can see any pending requests
in its first snapshot.

```elixir
snapshot = TmexAgents.subscribe_status(agent)
snapshot.pending # request IDs, kinds, and turn IDs

receive do
  {:tmex_agents_status, ^agent, updated} -> updated
end
```

Each update is a full snapshot. It includes driver state, keyboard ownership,
the active and last finished turn, pending request summaries, and pane exit
information. Use `pending/1` for full request details and `await/2` for turn
results. Use `unsubscribe_status/1` to stop status updates.

#### Show status in tmux

Start the indicator for an agent you want to watch:

```elixir
{:ok, indicator} = TmexAgents.TmuxStatus.start_link(agent)
```

In the agent's tmux window, open the tmux command prompt (normally
`Ctrl-b :`) and run these two commands:

```tmux
set-option -w pane-border-status top
set-option -p pane-border-format '#{?pane_dead,Stopped,#{?#{==:#{@tmex_agent_status_pid},#{pane_pid}},#{@tmex_agent_status},#{pane_title}}}'
```

The border shows **Waiting for permission** when a request is pending,
including when the indicator joins after the request arrived. It changes
as the agent resumes or finishes. Stop publishing with `GenServer.stop(indicator)`.

### Pick a worker to attach to

Run the picker in the terminal of your local Elixir session. Pass it the
running agents you want to see.

```elixir
TmexAgents.WorkerView.run([
  %{project: "API", name: "Review", agent: reviewer},
  %{project: "Web", name: "Tests", agent: tester}
])
```

The view prints each project's workers and their current status, including
**Waiting for permission**. Enter a worker number to attach, `r` to refresh,
or `q` to quit. Detaching returns control to your Elixir program. Pass
`mode: :watch` for a read-only attach.

## Why drive the TUI

Both CLIs also have structured modes (`claude -p`, stream-json, `codex exec`,
`codex app-server`). Those are the better choice for unattended work. The TUI
is the only mode that gives you:

- **The full user feature set**: slash commands, skills, pickers, `/rewind`,
  `/compact`, model and permission switching, exactly as a person has them.
- **A live session a person can join**: watch it read-only, or take the
  keyboard and hand it back.

tmex_agents makes driving the TUI as dependable as it can be, and is explicit
about where it cannot be.

## How it stays reliable

| Rule | What tmex_agents does |
| --- | --- |
| The screen guards input; it never gives results | Turn state and answers come from the CLI's hooks and session file. The screen is read only to check for dialogs, drafts and busy before typing. |
| Never type into the unknown | Every send checks: known screen, no dialog, no draft, composer present, no open turn, no person at the keyboard, pane still the same process. An unrecognized screen is a refusal. |
| Never retry blindly | A send returns `:ok`, `{:error, :not_sent, r}`, `{:error, :not_submitted, r}` or `{:error, :indeterminate, r}`. No automatic re-press of Enter. |
| Dialogs are reported, not guessed | A recognized dialog is surfaced as a typed request. Unknown dialogs stop the driver and wait for a person. |
| Isolation by default | Explicit argv, stripped environment, private config where the CLI allows it, auto-update off, private tmux server. |
| Strict permissions by default | Agents run with an explicit allow list and no permission dialogs. Opt in with `permission_requests: :ask` to have prompts surfaced as requests. |
| Versions are explicit | Each handler declares the CLI versions it was checked against and refuses others unless told otherwise. |

## Handlers

A handler knows one CLI: how to launch it, what its screens look like, where
its state lives. The driver loop is shared.

| Handler | CLI | v0.1 |
| --- | --- | --- |
| `TmexAgents.Claude` | Claude Code | yes |
| `TmexAgents.Codex` | Codex CLI | after v0.1 |
| your own | any TUI | implement `TmexAgents.Handler` |

Handlers ship recorded screen fixtures per CLI version, and the package ships
the tool to record new ones, so a handler can be refreshed after a CLI
release without guessing.

Record fixtures from your installed Claude Code (a throwaway private config
directory and a private tmux server; nothing of yours is touched):

```sh
mix tmex_agents.record                      # screens that need no login
mix tmex_agents.record --auth-dir DIR       # plus model turns, permission dialog
```

`DIR` is a private config directory you have logged into once with
`CLAUDE_CONFIG_DIR=DIR claude auth login`. Use the shared default, so the
one login covers agents, the live test and the recorder:

```sh
mix tmex_agents.record --auth-dir ~/.local/state/tmex_agents/claude-live
```

## gen_agent

tmex_agents is standalone, but its API is shaped so a `GenAgent.Backend`
adapter is thin: a TUI agent can sit next to gen_agent's other backends. See
[docs/design.md](https://github.com/joshrotenberg/tmex_agents/blob/main/docs/design.md#gen_agent-fit).

## Non-goals

- Reading answers or turn completion from the screen.
- Replacing the structured modes for unattended work. Use them there.
- Hiding that some things are unknowable through a TUI (for example, whether
  a prompt sent mid-turn steered the turn or started a new one).

## Documentation

API reference on [HexDocs](https://hexdocs.pm/tmex_agents) once published.
Design notes and decisions are in
[docs/design.md](https://github.com/joshrotenberg/tmex_agents/blob/main/docs/design.md)
(not published to Hex). The rules cite the notes "Driving the Claude Code and
Codex TUIs through tmux" (D, C, T sections).

## Development

    mix deps.get
    mix quality          # hex.audit, unused deps, format, compile -Werror, credo --strict, tests
    mix quality.types    # Dialyzer
    mix docs --warnings-as-errors
    mix test --include live   # one real Claude Code turn; see AGENTS.md

Driver tests run a fake agent program (`test/support/fake_claude.py`) in a
private tmux server. See [AGENTS.md](https://github.com/joshrotenberg/tmex_agents/blob/main/AGENTS.md)
for conventions and releasing.

## License

MIT. See [LICENSE](https://github.com/joshrotenberg/tmex_agents/blob/main/LICENSE).
