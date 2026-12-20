# Changelog

## 0.1.0 (2026-12-20)


### Features

* agent process, hook bridge, session follower and Claude handler ([64ddb96](https://github.com/joshrotenberg/tmex_agents/commit/64ddb962513cab0fcca482edc73e86b561f926fb))
* share one default config dir, claude-live, across agents, the live test and the recorder ([0c78afd](https://github.com/joshrotenberg/tmex_agents/commit/0c78afd9eb471b66ce5a7348d1b84039eca5aaf3))
* tmex_agents v0.1 with the Claude Code handler ([3ff167b](https://github.com/joshrotenberg/tmex_agents/commit/3ff167bfbf4894b66c8d05f1c3482f0813a55ae0))


### Bug Fixes

* emit a turn's text and usage before its result when the Stop hook leads the file ([c43f4f4](https://github.com/joshrotenberg/tmex_agents/commit/c43f4f4bc16cd69861f9c84abe3a2227222b234b))
* hold Claude Code's config lock while preseeding .claude.json ([8d35bc7](https://github.com/joshrotenberg/tmex_agents/commit/8d35bc798fff2ad3c2465eda4e352652acacab32))
* hold Claude Code's config lock while preseeding .claude.json ([0bd6056](https://github.com/joshrotenberg/tmex_agents/commit/0bd60564e17c962ae4dcf757c4816ec4b05b5c3d)), refs [#10](https://github.com/joshrotenberg/tmex_agents/issues/10)
* pass hook payloads and answers through the hook client as raw bytes ([9ea1dab](https://github.com/joshrotenberg/tmex_agents/commit/9ea1dabb712a3282f29016055c1ad2a2c04a1cec))
* pass hook payloads and answers through the hook client as raw bytes ([29e5d97](https://github.com/joshrotenberg/tmex_agents/commit/29e5d97c4dc0661391c02094dea353631e9711ec)), refs [#9](https://github.com/joshrotenberg/tmex_agents/issues/9)
* start one hook bridge per server and serialize preseed under concurrent starts ([fb4c565](https://github.com/joshrotenberg/tmex_agents/commit/fb4c565e9bea0ced6bea9c53ee2bf30fe9f0f413))

## Changelog
