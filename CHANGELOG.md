# Changelog

## 0.1.0 (2026-12-30)


### Features

* add a Codex CLI handler ([0fd6f91](https://github.com/joshrotenberg/tmex_agents/commit/0fd6f91393d83920b5b79f53a5aa4dcdc67ca4ef))
* add a local worker picker ([7f2606f](https://github.com/joshrotenberg/tmex_agents/commit/7f2606f14bbd31733b2fdf53a5b9129e0c0b4419))
* add a local worker picker ([7f2606f](https://github.com/joshrotenberg/tmex_agents/commit/7f2606f14bbd31733b2fdf53a5b9129e0c0b4419))
* add an agent status feed ([55da78b](https://github.com/joshrotenberg/tmex_agents/commit/55da78b0967f561dc9bef47c95af3c92429cb415))
* add an agent status feed ([55da78b](https://github.com/joshrotenberg/tmex_agents/commit/55da78b0967f561dc9bef47c95af3c92429cb415))
* agent process, hook bridge, session follower and Claude handler ([64ddb96](https://github.com/joshrotenberg/tmex_agents/commit/64ddb962513cab0fcca482edc73e86b561f926fb))
* **claude:** pass MCP servers with an mcp_servers option ([53ebeac](https://github.com/joshrotenberg/tmex_agents/commit/53ebeacdcb07f0c1389683b4eb961e476b36ad42))
* group and attach to workers from a local picker ([ba30fac](https://github.com/joshrotenberg/tmex_agents/commit/ba30fac344de459edfa36fd708f96e94446b66c7))
* publish agent status snapshots ([15f1388](https://github.com/joshrotenberg/tmex_agents/commit/15f1388c9790cf841c76fbce69fd348a2e9d97ee))
* publish agent status to tmux pane borders ([297615f](https://github.com/joshrotenberg/tmex_agents/commit/297615fc0b79335f8e3ec7f260672ccda9b0073a))
* share one default config dir, claude-live, across agents, the live test and the recorder ([0c78afd](https://github.com/joshrotenberg/tmex_agents/commit/0c78afd9eb471b66ce5a7348d1b84039eca5aaf3))
* show agent status in tmux ([6c6f2e1](https://github.com/joshrotenberg/tmex_agents/commit/6c6f2e18b95e73ae31ed111988facf9d7d9abc3d))
* show agent status in tmux ([6c6f2e1](https://github.com/joshrotenberg/tmex_agents/commit/6c6f2e18b95e73ae31ed111988facf9d7d9abc3d))
* tmex_agents v0.1 with the Claude Code handler ([3ff167b](https://github.com/joshrotenberg/tmex_agents/commit/3ff167bfbf4894b66c8d05f1c3482f0813a55ae0))


### Bug Fixes

* **claude:** find the composer when a multi-line draft has blank lines ([125653b](https://github.com/joshrotenberg/tmex_agents/commit/125653be1301da1b94fc3878d1d7655ca0d7fcc0))
* **codex:** refuse a link to a missing ~/.codex before creating the home ([a1d647e](https://github.com/joshrotenberg/tmex_agents/commit/a1d647efa3c210918e0db6e9fba83ba9b734ea43))
* emit a turn's text and usage before its result when the Stop hook leads the file ([c43f4f4](https://github.com/joshrotenberg/tmex_agents/commit/c43f4f4bc16cd69861f9c84abe3a2227222b234b))
* find the composer when a multi-line draft has blank lines ([e9be430](https://github.com/joshrotenberg/tmex_agents/commit/e9be43016481512426c1e765b577fc7941150420))
* guard the first prompt on Claude resume ([b76def2](https://github.com/joshrotenberg/tmex_agents/commit/b76def259973fad8cf962a6ee788e77487408f4f))
* guard the first prompt on Claude resume ([b76def2](https://github.com/joshrotenberg/tmex_agents/commit/b76def259973fad8cf962a6ee788e77487408f4f))
* hold Claude Code's config lock while preseeding .claude.json ([8d35bc7](https://github.com/joshrotenberg/tmex_agents/commit/8d35bc798fff2ad3c2465eda4e352652acacab32))
* hold Claude Code's config lock while preseeding .claude.json ([0bd6056](https://github.com/joshrotenberg/tmex_agents/commit/0bd60564e17c962ae4dcf757c4816ec4b05b5c3d)), refs [#10](https://github.com/joshrotenberg/tmex_agents/issues/10)
* pass hook payloads and answers through the hook client as raw bytes ([9ea1dab](https://github.com/joshrotenberg/tmex_agents/commit/9ea1dabb712a3282f29016055c1ad2a2c04a1cec))
* pass hook payloads and answers through the hook client as raw bytes ([29e5d97](https://github.com/joshrotenberg/tmex_agents/commit/29e5d97c4dc0661391c02094dea353631e9711ec)), refs [#9](https://github.com/joshrotenberg/tmex_agents/issues/9)
* report unconfirmed Claude resume on startup exit ([c79ade8](https://github.com/joshrotenberg/tmex_agents/commit/c79ade894ff466caf76d1db2b34e14904b130d9b))
* report unconfirmed Claude resume on startup exit ([c79ade8](https://github.com/joshrotenberg/tmex_agents/commit/c79ade894ff466caf76d1db2b34e14904b130d9b))
* report unconfirmed Claude resume on startup exit ([9f5cded](https://github.com/joshrotenberg/tmex_agents/commit/9f5cded9a8f9980ce481ba415056d59f69102259))
* send the first Claude resume prompt through pane guards ([27b0909](https://github.com/joshrotenberg/tmex_agents/commit/27b090918bb49929081621c4411aba62ba433930))
* settle transcript turns after later file growth ([c94b74b](https://github.com/joshrotenberg/tmex_agents/commit/c94b74b27816413d3bc4ee28c50f6a785b2d9c8b))
* settle transcript turns after later file growth ([c94b74b](https://github.com/joshrotenberg/tmex_agents/commit/c94b74b27816413d3bc4ee28c50f6a785b2d9c8b))
* settle transcript turns after later file growth ([6c6a892](https://github.com/joshrotenberg/tmex_agents/commit/6c6a89296fd23e05af1154c1547d844d6a2eb9a1))
* start one hook bridge per server and serialize preseed under concurrent starts ([fb4c565](https://github.com/joshrotenberg/tmex_agents/commit/fb4c565e9bea0ced6bea9c53ee2bf30fe9f0f413))
* verify the requested Claude resume session ([fc33c23](https://github.com/joshrotenberg/tmex_agents/commit/fc33c23e8dfcd89d2e1f4b3e03a7b94897b056d6))
* verify the requested Claude resume session ([fc33c23](https://github.com/joshrotenberg/tmex_agents/commit/fc33c23e8dfcd89d2e1f4b3e03a7b94897b056d6))
* verify the requested Claude resume session ([516f32c](https://github.com/joshrotenberg/tmex_agents/commit/516f32c4d7da72e8163bd16ed6bbcd96cdf8609e))

## Changelog
