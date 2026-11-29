---
kind: rule
core: false
---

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
