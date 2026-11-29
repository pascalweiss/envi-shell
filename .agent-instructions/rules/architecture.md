---
kind: rule
core: false
---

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
