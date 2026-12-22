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

# Coding-agent skills (`agent-skills/`)

Envi ships knowledge and workflows for coding agents as **skills** in the open Agent Skills
format: `agent-skills/<name>/SKILL.md` plus any resources next to it. The YAML frontmatter
holds `name`, equal to the folder name, and `description`, which is the discovery trigger and
so states *when* to use the skill.

**`agent-skills/` is content only.** Envi does not install, link or select these skills, and it
never edits an agent's instruction file (`CLAUDE.md`, `AGENTS.md`) on any machine. Whoever
integrates envi copies the skills into the skill directories of the coding agents it serves,
and which skills a machine gets is the integrator's concern, not envi's. These skills are not
the same thing as this repository's own instructions in `.agent-instructions/`: those tell an
agent how to work on envi, the skills are what envi ships.

- Add a skill: create `agent-skills/<name>/SKILL.md`. It reaches the agents with the
  integrator's next copy. A skill may reference an envi tool (`repo-cleanup` uses `gitscan`).
- Frontmatter beyond `name` and `description` (`metadata`, and `when`, `uses`, `agents` and
  `invocable` on `repo-cleanup`) is informational. Nothing in envi reads it, and agents ignore
  keys they do not define.
- Where a skill came from elsewhere, a `SOURCE.md` next to it records origin and licensing;
  that applies to skills whose upstream dropped them, which are maintained here from then on.

# Architecture

## Components

- **Setup system** (`setup/`): modular installation with interactive user configuration.
  zsh is mandatory: the installer installs Oh-My-Zsh and makes zsh the default shell.
  Remote install: `sh -c "$(curl -fsSL https://raw.githubusercontent.com/pascalweiss/envi-shell/main/setup/install.sh)"`,
  local install: `./setup/install.sh`.
- **Runtime environment** (`executables/sbin/enviinit`): the environment initialization every
  shell loads.
- **Configuration**: defaults in `defaults/`, per-machine configuration in `config/`.
- **Integrations** (`integrations/`): one subfolder per tool, each with an `init.sh` and any
  tool-specific config files (`tmux.conf`, `gitconfig`, `config.toml`). **A setting that
  belongs to a specific external tool lives here, not in `enviinit` or `defaults/`.** Tool
  configs that should be the same on every machine (atuin, tmux, zsh, git, ghostty, alacritty)
  are symlinked from the repository into the tool's expected location with the
  `link_with_backup` helper (`executables/bin/commons`), so edits are versioned and reach
  every machine.
- **Executables**: organized by platform, `bin/` universal, `macbin/` and `linuxbin/` per OS.

## Configuration files

- `defaults/packages_os_brew.txt`: Homebrew formulas installed during setup (cross-platform)
- `defaults/packages_os_brew_casks.txt`: Homebrew casks (fonts, GUI apps), macOS only, skipped on Linux
- `config/envi_rc`: the main bootstrap file
- `config/envi_shortcuts`: user-defined aliases and functions
- `executables/sbin/enviinit`: the runtime initialization sourced by the shell

## Shell initialization flow

**Keep this section current when changing shell initialization.**

```
Shell startup (.zshrc)
  ↓
source ~/.envi_rc
  ↓
enviinit: complete environment initialization
  ├── Load config/envi_env (variables like TMUX_ENABLED, SSH_AGENT_ENABLED, ENVI_TMUX_ONLY)
  ├── Load config/envi_locations
  ├── Set PATH, colors, UTF-8 locale
  ├── Tool integrations (conditional on ENVI_TMUX_ONLY)
  │   ├── Minimal mode (ENVI_TMUX_ONLY=true, outside tmux): Homebrew, SSH only
  │   └── Full mode (default, or inside tmux): all tools, including Oh-My-Zsh, fzf-tab, Atuin, zoxide, bat, eza, Node
  │       → Oh-My-Zsh loads HERE → compdef becomes available
  │       → fzf-tab zstyles applied AFTER OMZ (the plugin itself is loaded via OHMYZSH_PLUGINS)
  │       → Atuin loads AFTER Oh-My-Zsh so its Up/Ctrl+R bindings win
  │       → zoxide/bat/eza follow; each integration is a no-op if its binary is missing
  ├── Shortcuts and completions (AFTER tool integrations)
  │   ├── defaults/default_shortcuts.sh
  │   └── config/envi_shortcuts  ← compdef is available here
  └── Interactive features (SSH agent startup, tmux auto-start)
  ↓
Powerlevel10k theme loading (if POWERLEVEL10K_ENABLED=true, zsh only)
```

**Shortcuts load after the tool integrations, and must stay there.** Oh-My-Zsh, and with it
`compdef`, is then already available, so `config/envi_shortcuts` can register completions such
as `source <(gardenctl completion zsh)` without guards.

## Where a default lives

Envi-shipped defaults sit next to their consumers as `: "${VAR:=default}"`:

- **`enviinit`** defines the envi-wide variables it consumes: `ENVI_256_COLORS`, `ENVI_UTF_8`,
  `ENVI_TMUX_ONLY`, `TMUX_ENABLED`.
- **Each `integrations/<tool>/init.sh`** defines its tool's: `OHMYZSH_PLUGINS` in zsh,
  `ATUIN_ENABLED` in atuin, `SSH_AGENT_ENABLED` in ssh, `TMUX_AUTO_ATTACH`, `TMUX_SHOW_HELP`
  and `TMUX_SPLIT_FOLLOW_PWD` in tmux.
- **`config/envi_env`** holds per-machine overrides only. Because `:=` assigns only when the
  variable is unset, a value set there wins.

So a new envi default (a new entry in `OHMYZSH_PLUGINS`, say) reaches every machine with the
next `git pull && exec zsh`, without editing any machine's `config/envi_env`, and a machine can
still pin its own value.

`ENVI_TMUX_ONLY=false` (the default) initializes fully in every shell. `ENVI_TMUX_ONLY=true`
initializes minimally outside tmux and fully inside it, which avoids initializing twice when
tmux opens a pane and makes startup much faster for someone working mostly in tmux.

## Implementation details

- `enviinit` runs for every shell and does everything: the universal environment setup and the
  interactive features. Interactive features check `[ -n "$PS1" ]` so they run only in
  interactive shells.
- Defaults load first, then the user configuration that overrides them.
- tmux commands do not use `exec`, so shell initialization can complete.
- Every boolean check is a string comparison, `[ "$VAR" = "true" ]`.
- NVM loads automatically when `~/.nvm/nvm.sh` exists, with no configuration.

# Coding style, tests and safety

## Bash

- Scripts start with `#!/usr/bin/env bash`. Prefer POSIX-compatible constructs where it costs
  nothing, and use Bash features where they help. A script whose failure should stop it uses
  `set -euo pipefail`. Quote variables.
- Indentation is spaces, never tabs. New files use 4 spaces; an existing file keeps the width
  it already has (a few use 2), so a change does not reformat it.
- Functions are `lower_snake_case`, small and composable (`add_symlink`, `contains` in
  `executables/bin/commons`).
- Helper files are `lower_snake_case` too (`_func_*.sh`, `default_*.sh`). Executables have no
  extension, live in `executables/{bin,macbin,linuxbin}` and are executable (`chmod +x`).
- A tool needing more than a script gets a wrapper in `bin/` or `macbin/` and its code in
  `executables/lib/<tool>/`, with a `README.md` there for the design.
- Lint with `shellcheck <script>` when it is installed.

## Tests

- `bash test/test_installation.sh` builds a Docker image and verifies the installation,
  aliases and tmux. It needs Docker.
- New tests go under `test/` as `test_*.sh`, run non-interactively and fail fast (`set -e`).
- A tool with its own test suite keeps it next to the tool (`executables/lib/vivctl/test/run.sh`).

## What never goes into the repository

The repository is public. No secret, token or password, and no personal data (addresses,
letter texts, account details), in code, configuration, tests or examples. Machine-specific
settings belong in `config/`, which holds overrides, never secrets.

Be careful with the shell startup path (`enviinit` and every `integrations/*/init.sh`): it runs
in every shell on every machine, so an error or a slow call there reaches all of them.

# Custom commands

Every command envi puts on the PATH, with what it does. A new command gets its entry here in
the same commit.

- `git whoami`: show the current git user.
- `renamenice [FILES...]`: normalize file names (lower case, underscores, umlaut conversion).
- `fake-server <port>`: start a development HTTP server in Docker.
- `netinfo`: show network interface information.
- `gitscan [ROOT...]`: find every git repository (main, worktree, bare) and report uncommitted, unpushed or unpulled work. The default view shows only repositories needing attention; `--all` lists clean ones, `--json` and `--porcelain` are for agents and scripts. Discovery is pruned for speed and configurable via `GITSCAN_ROOTS`, `GITSCAN_MAX_DEPTH`, `GITSCAN_PRUNE` and `GITSCAN_JOBS`.
- `tmux-prune`: close tmux sessions that are no longer needed: detached, every pane holding only an idle shell (the whole process tree is checked, so a background job or a program in a subshell keeps the session), and no activity for `--idle` (default `30m`). `--orphaned` also closes detached sessions whose pane directories no longer exist, such as a removed ticket worktree, whatever runs in them. A session running Claude Code in any pane is always kept, with or without `--orphaned`. It lists the candidates and asks; `-n` only lists, `-y` skips the question, `-v` shows why each kept session was kept.
- `tmux-status-refresh`: background process that `tmux.conf` starts once per tmux server. It keeps the git branch and dirty marker of the visible panes, the container count and the Kubernetes context in `@envi-*` options, which the status bar and pane borders read. A `#(command)` in those formats would be started by the tmux server while it draws, which delays typing in every terminal. Not meant to be run by hand.
- `docscan <files-or-dir>`: **macOS only.** Turn photos of paper documents into clean scans: Vision detects the sheet, Core Image dewarps it and removes the shadow gradient. Writes to `<input>/cleaned`, never touches the originals, `--pdf` collects the pages. The command in `macbin/` is a wrapper; the tool is `executables/lib/docscan/docscan.swift`, compiled on first use into `DOCSCAN_CACHE` and rebuilt whenever the source checksum changes. Needs the Xcode Command Line Tools, nothing else.
- `mkletter <letter.md>`: render a Markdown file into a DIN 5008 letter PDF. The YAML frontmatter carries the layout (sender, recipient, annotations, date, subject, signatures, enclosures), the Markdown below it is the letter text. The wrapper in `bin/` only glues existing tools together: pandoc converts the body to Typst markup, yq converts the frontmatter to JSON, typst renders, and the DIN 5008 geometry itself comes from `@preview/letter-pro:3.0.0`, pinned and fetched from the Typst registry on first use. The template is `executables/lib/mkletter/letter.typ`; `MKLETTER_TEMPLATE` points at a different one. Field reference and reasoning are in `executables/lib/mkletter/README.md`, and `example.md` next to it exercises every field.
- `vivctl <command>`: **macOS only.** Manage Vivaldi tabs and tab stacks (create, name, color, add to, dissolve, close, move between windows) for scripts and agents. `vivctl start` runs Vivaldi on a profile of its own (`VIVCTL_PROFILE`, default `~/Library/Application Support/Vivaldi-Ctl`) under a small daemon that talks to the browser UI over a private CDP pipe, so no debug port is open, and exposes only a whitelist of operations on a `0600` unix socket. The daemon starts locked: `vivctl unlock` runs a Touch ID check (`touchid.swift`, compiled on first use) that opens it for 60 minutes (only `next-stack` and `previous-stack`, which step through stacks for keyboard shortcuts, work without it); over SSH `vivctl unlock --password` does the same with a password of vivctl's own (`vivctl set-password`, confirmed by Touch ID, stored as an scrypt hash). `tabs` cuts query and fragment off URLs. It can also read pages and drive them like Playwright (`read`, `elements`, `navigate`, `click`, `type`, `select`, `press`, `scroll`, `focus`, `screenshot`) with fixed commands only, no `eval`. Page scripts run in an isolated world, reach into open shadow roots and same-origin iframes, and every input is verified with a scripted fallback for background tabs; `VIVCTL_DENY` blocks hosts. `vivctl install-app` builds `~/Applications/Vivaldi Ctl.app` from `launcher.swift`, the Dock icon and default browser that always lands in the Vivaldi vivctl runs. Live tests: `executables/lib/vivctl/test/run.sh`. The wrapper in `macbin/` finds Node; the tool is `executables/lib/vivctl/vivctl.mjs`. Design, the Vivaldi calls it relies on and the threat model are in `executables/lib/vivctl/README.md`; the agent skill is `agent-skills/vivctl`.

# Git

## Repository

| Setting | Value |
|---|---|
| Remote | GitHub, `pascalweiss/envi-shell` |
| Commit scope | the tool, integration or command the change is about (`tmux`, `vivctl`, `wezterm`), omitted for a change across many |
| Default branch | `main` |

envi has no Jira project and no tickets. Small changes are committed on `main` directly; a
larger one gets a branch and is merged with `git merge --no-ff`.

## Commits

- Subjects follow Conventional Commits: `<type>(<scope>): <description>`, imperative, no
  trailing period, for example `feat(tmux-prune): close detached tmux sessions that only hold an idle shell`.
  The type is one of `feat`, `fix`, `refactor`, `test`, `docs`, `chore`, `ci`, `build`,
  `perf`, `style`.
- **No `Co-authored-by:` trailers.** A commit is attributed only to the human who made it.
  `.githooks/commit-msg` rejects such a trailer, but only where
  `git config core.hooksPath .githooks` has been set, so do not rely on it.
- Stage the files the change is about by name rather than `git add .`, and look at
  `git diff --cached --name-only` before committing.
