---
kind: rule
core: true
---

The instructions for AI agents in this repository are written in `.agent-instructions/`
and compiled by `agent-instructions` into the files each provider reads (`CLAUDE.md`,
`AGENTS.md`, `.claude/`, `.agents/` and every other path listed in
`.agent-instructions/manifest.json`). A generated file is never edited directly, because
every provider must receive the same input: change the fragment and run
`agent-instructions compile .`. The fragment and its output belong in the same commit,
and `agent-instructions compile --check .` fails until they agree. An agent that cannot
run `agent-instructions` does not change instructions at all, and says in its ticket or
merge request that an instruction change is needed.
