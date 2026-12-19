# AGENTS.md

## Project

tmex_agents drives agent TUIs (Claude Code first) through tmux from Elixir:
turn state and answers from the CLI's hooks and session file, the screen
only as an input guard, and a person able to watch or take over. Pre-1.0;
to be published on Hex as `tmex_agents` once tmex is. Profile: lib.

## Layout

| Path | Contents |
|---|---|
| `lib/tmex_agents.ex` | Public API: start, send, command, await, pending, respond, subscribe, attach_command, yield, reclaim, interrupt, stop, info |
| `lib/tmex_agents/agent.ex` | One GenServer per agent: states, turns, terminal events, leases, periodic checks |
| `lib/tmex_agents/send.ex` | The guarded send under `Tmex.Lock` (guard, paste, echo, guard, Enter) |
| `lib/tmex_agents/hooks/bridge.ex` | Unix-socket hook bridge, one per tmex server |
| `priv/hook_client.escript` | Hook command the CLI runs; posts the payload, prints the answer |
| `lib/tmex_agents/follower.ex` | Session file (JSONL) follower from a byte offset |
| `lib/tmex_agents/claude.ex` | Claude Code handler: launch, preseed, classify, parse_record, hooks, answers |
| `lib/tmex_agents/handler.ex` | The handler behaviour |
| `lib/tmex_agents/{event,turn,request,screen,fixture}.ex` | Data types, escape-aware screen helpers, fixture format |
| `lib/mix/tasks/tmex_agents.record.ex` | `mix tmex_agents.record`: capture fixtures from the installed CLI |
| `test/fixtures/claude/<version>/` | Recorded screens and scrubbed session files |
| `test/support/fake_claude.py` | Fake agent program for driver tests |
| `docs/` | Design notes and decisions, not published |
| `guides/` | User documentation, published as ExDoc extras (none yet) |

## Setup

Elixir 1.18+ on OTP 27+ (CI: 1.18/27 and 1.20/29), tmux 3.5a+ (CI: 3.8),
`escript` and `python3` on `PATH`. `mix deps.get`.

## Gates

Run before every push. CI runs the same commands.

    mix quality          # audit, unused deps, format, compile -Werror, credo --strict, tests
    mix quality.types    # Dialyzer
    mix docs --warnings-as-errors

`mix test --include live` adds real Claude Code turns (haiku): one agent's
round trip, and a soak that starts `TMEX_AGENTS_LIVE_AGENTS` (default 4)
agents at once on one server and one config directory. It uses a
private config directory: `TMEX_AGENTS_LIVE_CONFIG_DIR`, default
`~/.local/state/tmex_agents/claude-live`, logged in once with
`CLAUDE_CONFIG_DIR=<dir> claude auth login`. It never approves a dialog.

## Conventions

- Conventional Commits for commits and PR titles (release-please reads them).
- No AI attribution lines in commits or PRs.
- Public functions get `@doc` and `@spec`.
- Never use or modify the user's own Claude config (`~/.claude`, `~/.claude.json`), sessions or tmux server, in code or tests.
- The screen gates input only. Never read answers or turn ends from it.
- Screen rules come from recorded captures. Re-record fixtures after a CLI upgrade with `mix tmex_agents.record`; a rule written from a description is marked hand-written in its test.
- Every turn ends in exactly one terminal event; never retry Enter.

## Releasing

Merge the release-please PR. The publish job in `release-please.yml` runs
`mix quality` and `mix hex.publish --yes` with the `HEX_API_KEY` secret.
Tags are `vX.Y.Z`. Publishing needs tmex on Hex first (Hex refuses git
dependencies).
