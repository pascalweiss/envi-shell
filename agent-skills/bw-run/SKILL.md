---
name: bw-run
description: >-
  Use when a task needs a token, API key, password or any credential (GitLab,
  GitHub, Atlassian/Jira, Paperless, deploy keys, ...), or when a git push/fetch
  fails with a publickey / "Permission denied" error. This machine has a
  Bitwarden-backed secret broker `bw-run` that injects secrets as environment
  variables into a command after a one-time unlock, so you never ask the user to
  paste a secret and never handle the value yourself.
metadata:
  envi: "true"
---

# bw-run: use secrets, never ask the user to paste them

This machine has a secret broker called **`bw-run`** (an ssh-agent-style tool backed by
a dedicated Bitwarden vault). When a task needs a token / API key / credential (GitLab,
GitHub, Paperless, Atlassian, deploy keys, ...), do **not** ask the user to paste it and
do **not** hardcode it. Run the command through `bw-run`, which injects the needed
secrets as environment variables into the child process after a one-time unlock (then
serves them from memory for ~1h).

The trigger is the *symptom*, not the word "secret": an ssh push failure or a "need a
token" situation is a credential task even when it does not look like one.

## Golden rule: USE secrets, never READ them
The secret value must never enter your context, output, or logs. **Never** run `env`,
`printenv`, `echo $TOKEN`, `bw-run env`, `cat` on a secret, `curl -v`, and never write
a secret to a file or print it back. Only the child process may see the value. To prove
a secret is set, print its length, never its content.

## How to run
- Env-aware tools (preferred, no quoting, and the secret never appears in argv):
    bw-run glab api projects/...        # reads GITLAB_TOKEN itself
    bw-run gh repo list                 # reads GH_TOKEN / GITHUB_TOKEN itself
- Inject into a tool that does NOT read the env (e.g. a curl header). Single-quote so
  the CHILD shell expands the variable, not yours:
    bw-run bash -c 'curl -H "Authorization: Token $PAPERLESS_TOKEN" https://.../api/'
- Git push/fetch when you have no usable ssh key (SSH uses keys, not env vars, so bridge
  via an HTTPS remote + token). Single-quote so the CHILD shell expands the token, and it
  never lands in your output. This pushes the current HEAD once without changing the
  repo's configured remote:
    bw-run bash -c 'git push https://oauth2:$GITLAB_TOKEN@git.example.com/<group>/<repo>.git HEAD:main'
    bw-run bash -c 'git push https://x-access-token:$GITHUB_TOKEN_NEO@github.com/<owner>/<repo>.git HEAD:main'
- Interactive shell with secrets loaded, then use $VAR normally:
    bw-run --shell

## When the vault is locked: never surprise the user with a dialog
A plain `bw-run <cmd>` opens a Touch ID sheet or a password prompt on the user's screen
while the vault is locked. So by default use the calls that never do:

- **Run something only if the vault is unlocked:** `bw-run --if-unlocked <cmd>`. While it is
  locked nothing runs, and the call ends at once with exit code **77** and says what the
  user has to run. This also covers a tool that calls `bw-run` itself, even
  when the vault locks while it runs: `bw-run --if-unlocked <tool>`.
- **Ask for the state:** `bw-run --is-unlocked` exits 0 (unlocked) or 1 (locked).
- **Wait for it:** tell the user once that you need the vault, then wait in the background
  and go on when the command ends. Where `wait-until` is installed:
      wait-until --name "Bitwarden unlocked" -- bw-run --is-unlocked
  otherwise (it gives up after 4 hours with exit code 1):
      for i in $(seq 720); do bw-run --is-unlocked >/dev/null && exit 0; sleep 20; done; exit 1
  Run it as a background command of its own. Never put a plain `bw-run <cmd>` into such a
  loop: it would open a dialog on every round.

**Open the dialog only when the user is known to be at the Mac**, because they just said so
or asked for the unlock: run `bw-run true` and tell them to tap the sensor. Callers that need
the vault at the same time share that one dialog. Exit code 77 means that nobody
answered it or that no dialog was possible: do not repeat it, ask the user to run
`bw-run true` at the Mac, or `bw-run --password true` in a terminal of their own (over SSH
with `ssh -t`), and wait as above. Never try to supply the password, and never put a
password on a command line or in the environment.

- An unknown option is an error (exit code 2), `bw-run --help` lists all of them.
- `bw-run --stop-agent` wipes the secrets from memory; the agent also auto-expires.

## Which secrets exist
- Run `bw-run --if-unlocked bw-run-selftest`, it lists each provisioned variable with its length (never the
  value), so you can see what is available without revealing anything.
- The reference list (variable names only, no secret values) lives in
  `~/.envi/integrations/bitwarden/bw-env`.

## More detail
Full documentation: `~/.envi/integrations/bitwarden/README.md`.
