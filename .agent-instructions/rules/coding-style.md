---
kind: rule
core: false
---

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
