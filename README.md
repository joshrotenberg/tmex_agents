# tmex_agents

Drive agent TUIs (Claude Code and Codex first) through tmux from Elixir, with
the full interactive feature set, and let a person watch or take over at any
time.

> Status: design. This README is the target for v0.1; nothing is implemented
> yet. See [docs/design.md](docs/design.md). Built on [tmex](https://github.com/joshrotenberg/tmex).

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

## Usage (target API)

```elixir
{:ok, server} = Tmex.Server.start_link(mode: :detached, name: :agents)

{:ok, agent} =
  TmexAgents.start(server, TmexAgents.Claude,
    cwd: "/work/repo",
    model: "sonnet",
    allowed_tools: ["Read", "Grep", "Glob"],
    permission_requests: :ask,                     # default :deny
    prompt: "Read the README and summarize it"   # first turn needs no typing
  )

# Wait for the turn to end; the answer comes from the Stop hook / session file.
{:ok, %TmexAgents.Turn{status: :completed, text: text}} = TmexAgents.await(agent)

# Next turn.
{:ok, turn} = TmexAgents.send(agent, "Now list the open TODOs")
{:ok, %TmexAgents.Turn{}} = TmexAgents.await(turn, timeout: :timer.minutes(10))

# Slash commands, as a person would type them.
:ok = TmexAgents.command(agent, "/compact")

# Requests the agent is waiting on (permission prompts, questions).
{:ok, [%TmexAgents.Request{id: id, kind: :permission, tool: "Write"}]} =
  TmexAgents.pending(agent)
:ok = TmexAgents.respond(agent, id, :allow_once)

# Events: turn started/ended, request raised/resolved, person attached, died.
TmexAgents.subscribe(agent)

# Let a person in. The driver stops typing while they hold the keyboard.
TmexAgents.attach_command(agent)            # read-write
TmexAgents.attach_command(agent, :watch)    # read-only
:ok = TmexAgents.yield(agent)               # hand the keyboard over
:ok = TmexAgents.reclaim(agent)             # take it back after reconciling

TmexAgents.interrupt(agent)
TmexAgents.stop(agent)
```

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

## gen_agent

tmex_agents is standalone, but its API is shaped so a `GenAgent.Backend`
adapter is thin: a TUI agent can sit next to gen_agent's other backends. See
[docs/design.md](docs/design.md#gen_agent-fit).

## Non-goals

- Reading answers or turn completion from the screen.
- Replacing the structured modes for unattended work. Use them there.
- Hiding that some things are unknowable through a TUI (for example, whether
  a prompt sent mid-turn steered the turn or started a new one).

## License

MIT.
