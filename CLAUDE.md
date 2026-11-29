The instructions for AI agents in this repository are written in `.agent-instructions/`
and compiled by `agent-instructions` into the files each provider reads (`CLAUDE.md`,
`AGENTS.md`, `.claude/`, `.agents/` and every other path listed in
`.agent-instructions/manifest.json`). A generated file is never edited directly, because
every provider must receive the same input: change the fragment and run
`agent-instructions compile .`. The fragment and its output belong in the same commit,
and `agent-instructions compile --check .` fails until they agree. An agent that cannot
run `agent-instructions` does not change instructions at all, and says in its ticket or
merge request that an instruction change is needed.

# envi

Envi Shell is a cross-platform (macOS and Linux) development environment setup written in Bash:
automated shell configuration, custom commands, and per-tool integrations. The repository is
public on GitHub (`pascalweiss/envi-shell`), so nothing personal or secret belongs in it.

## Language and style

Everything in this repository is English: code, comments, documentation, commit messages,
branch names, log and error messages. No em-dashes or en-dashes in any prose; use commas,
parentheses, colons or a new sentence.

## Where things are

| Path | What it holds |
|---|---|
| `setup/` | the interactive installer, `install.sh` and the modular `_func_*.sh` it sources |
| `executables/` | the custom commands: `bin/` cross-platform, `macbin/` and `linuxbin/` per OS, `sbin/enviinit` the runtime init, `lib/<tool>/` the larger tools behind a wrapper |
| `integrations/` | one folder per external tool, with its `init.sh` and its config files |
| `defaults/` | envi's default configuration and package lists |
| `config/` | the per-machine configuration and overrides |
| `agent-skills/` | skills for coding agents, shipped as content |
| `test/` | Docker-based installation tests |

The rest of the instructions are rules of their own:

- `architecture.md`: the components, the shell initialization order, and where a default lives
- `commands.md`: every custom command and what it does; keep it current when adding one
- `agent-skills.md`: how the skills in `agent-skills/` are written and how they reach agents
- `coding-style.md`: Bash conventions, tests, and what never goes into the repository
- `git.md`: commit format and the commit rules
