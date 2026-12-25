# Bitwarden Secret Agent (`bw-run`)

An ssh-agent-style broker for a dedicated, AI-only Bitwarden vault. Unlock once
with your master password, then scripts and AI tools read the listed secrets
from an in-memory daemon (Unix socket, TTL) without re-authenticating. Secrets
are never written to disk.

Cross-platform by design: the default unlock is `bw unlock` (master password on
the CLI), identical on macOS and headless Linux, no platform-specific code. On
macOS you can optionally unlock with **Touch ID** instead (see below).

## Files
| File | Purpose |
|------|---------|
| `bw-run.sh` | Wrapper behind the `bw-run` command: unlock + resolve + inject env |
| `secret-agent.py` | Background daemon holding secrets in memory (backend-agnostic) |
| `keychain-touchid.swift` | macOS-only: store/read the master password behind a Touch ID check |
| `touchid-race.py` | macOS-only: race the Touch ID sheet against a keypress (finger vs. any key) |
| `resolve-refs.py` | Extract one bw-env reference from a single `bw list items` dump (no per-secret `bw get`) |
| `bw-env.example`  | Copy to `bw-env`, list your secret references (no secrets) |
| `test/test_bw_run.py` | Tests with stand-ins for `bw` and Touch ID, no real vault and no dialog |
| `init.sh` | Exposes the `bw-run` command; defaults `BW_SECRET_AGENT_TTL` |

## One-time setup (per machine)
```bash
# Tooling: bw + python3
brew install bitwarden-cli             # macOS
# install bw CLI                       # Linux

bw login <ai-account-email>            # log the CLI into the DEDICATED AI account
cp integrations/bitwarden/bw-env.example integrations/bitwarden/bw-env
$EDITOR integrations/bitwarden/bw-env  # match your AI-vault item names
exec zsh                               # pick up the `bw-run` command
```

## Use
```bash
bw-run <command> [args...]   # first run: prompts master password once
bw-run --shell               # open a shell with secrets loaded (use $VAR directly)
bw-run --password true       # unlock with the master password, no Touch ID (SSH)
bw-run --if-unlocked <cmd>   # run only if unlocked already, else exit 77, no dialog
bw-run --is-unlocked         # exit 0 unlocked, 1 locked, no dialog
bw-run --agent-status        # the same in words, always exits 0
bw-run --stop-agent          # wipe secrets from memory now
bw-run --help
```

### Exit codes
Once the command runs, its own exit code is the result. Before that:

| Code | Meaning |
|------|---------|
| 1 | an error (not logged in, wrong password, no `bw-env`), or no command given |
| 2 | wrong usage: an unknown option is never taken for a command |
| 77 | the vault is locked, and this call did not unlock it; the command was not run |

77 comes from `--if-unlocked`, from a dialog nobody answered, and from a call without a
terminal when Touch ID cannot be used, because nobody could answer the password prompt.

`--if-unlocked` also holds for a `bw-run` that the command calls itself: it is passed on as
`BW_IF_UNLOCKED=true`, and only an explicit `--password` overrides it.

### Several callers at once
The first caller that finds the vault locked holds a lock while it asks. The others wait for
it (up to `BW_UNLOCK_WAIT` seconds, default 120) and then use its agent, so there is one
dialog. If that dialog is not answered, waiting callers without a terminal end with 77
instead of opening one dialog after the other; a caller on a terminal may then ask itself.
`--password` never waits, so it works over SSH while a sheet is open on the Mac. The lock is
not held while a password prompt is open, because a prompt has no time limit.

### Values
A value arrives as it is in the vault, line breaks inside it included. Only line breaks at its
very end are dropped, as `$(...)` in a shell does.

### Usage patterns (cleanest first)
```bash
# 1. Tools that read their token from the env, no wrapping, no quoting.
#    (Also safest: the secret never appears in the process argv.)
bw-run glab api projects/...        # reads GITLAB_TOKEN
bw-run gh repo list                 # reads GH_TOKEN / GITHUB_TOKEN

# 2. Interactive: open a shell once, then use $VAR normally.
bw-run --shell
#   inside: curl -H "Authorization: Token $PAPERLESS_TOKEN" https://.../api/...

# 3. One-off injection into a tool that does NOT read the env (e.g. a curl
#    header). Single-quote so the CHILD shell expands $VAR, not your shell:
bw-run bash -c 'curl -H "Authorization: Token $PAPERLESS_TOKEN" https://.../api/'
```
Never print the value: avoid `env`, `echo $VAR`, `curl -v`.
- TTL: `BW_SECRET_AGENT_TTL` seconds (default 3600). Per-machine override in `config/envi_env`.
- Disable entirely: `BW_SECRETS_ENABLED=false`.
- Socket, PID file and lock live in `$XDG_RUNTIME_DIR` (Linux) or `$TMPDIR` (macOS), never secrets.

## Touch ID unlock (macOS)
Replace the once-per-TTL master-password prompt with a fingerprint. Opt-in:

```bash
bw-run --setup-touchid    # type the master password once; it is stored + verified
bw-run --touchid-status   # show whether the next unlock uses Touch ID
bw-run --remove-touchid   # delete the stored password, back to password prompts
```

After setup, the first `bw-run` per TTL shows a Touch ID sheet:

```
Touch ID: place your finger on the sensor, or press any key to use the password...
```

Just **place your finger**, no keyboard needed. Or **press any key** to abort to the
master-password prompt. Everything else is unchanged. Needs the Swift toolchain
(Xcode Command Line Tools) and a Mac with Touch ID.

**Over SSH / in tmux:** you cannot tap Touch ID over SSH. Run
`bw-run --password true` (or `bw-run --password <cmd>`, `bw-run --password --shell`):
it skips the Touch ID sheet and asks for the master password right away. Without the
flag, press any key at the sheet and type the master password instead. There is no local-vs-remote auto-detection on purpose:
with a persistent tmux server attached from both the console and SSH (and env vars
going stale), it cannot be guessed reliably, so the keypress is the manual escape.
The keys you press to abort are flushed from the terminal before the password
prompt, so nothing you type leaks into it. If you neither tap nor press a key, the
sheet times out after `BW_TOUCHID_TIMEOUT` seconds and falls back to the password.

**No controlling terminal (scripts / coding agents).** A script or coding agent
running `bw-run` has no keyboard for the keypress escape. By default Touch ID is
then skipped, and since nobody could answer the master-password prompt either, the
call ends with exit code 77. Set `BW_TOUCHID_HEADLESS=true` and it instead pops a **bare Touch
ID sheet** on the Mac (no keypress escape, still bounded by `BW_TOUCHID_TIMEOUT`):
the agent runs `bw-run`, you tap the sensor, and the unlock completes, no extra
terminal needed. Enable this only on a Mac you physically sit at. Leave it `false`
on any machine you reach over SSH, otherwise an agent running there would pop a
sheet on the remote Mac that nobody is present to tap (unlock those the normal
way: SSH in yourself and answer the keypress/password prompt).

**Control:** `BW_TOUCHID_ENABLED` is `auto` (default: use it once a password is
stored) or `false` to force the password prompt on a given machine.
`BW_TOUCHID_HEADLESS` (default `false`) gates the bare-sheet path above for
terminal-less callers. `BW_TOUCHID_TIMEOUT` (default 30) bounds the sheet wait. On
Linux the whole path is skipped, so servers keep prompting for the password as
before.

**How, and its limit.** The master password is kept in the login Keychain
(`WhenUnlockedThisDeviceOnly`, never synced) and handed back only after this
tool's `LAContext.evaluatePolicy` Touch ID check succeeds. Note this is an
**app-level** gate, not an OS-enforced biometric ACL: macOS only enforces a
`.biometryAny` keychain ACL for apps signed with an Apple Developer Team ID +
`keychain-access-groups` entitlement, which an unsigned CLI cannot have (ad-hoc
signing that entitlement gets the process killed). So another local app could, in
principle, reach the item via a login-keychain-password prompt without Touch ID.
Trade-off: the master password now lives at rest (Keychain-encrypted) instead of
never being stored. The dedicated AI-only account keeps the blast radius bounded;
if you are not comfortable with the password at rest, do not run `--setup-touchid`.

## Teaching coding agents about `bw-run`
So that a coding agent knows to use `bw-run` (instead of asking you to paste secrets),
`bw-run` ships as an envi **skill** in the open Agent Skills format:
`agent-skills/bw-run/SKILL.md`. Envi only provides the file. Whoever integrates envi copies
it into the skill directories of the coding agents on a machine, where each agent discovers
it on its own. A machine that must **not** use the secret broker needs an integration that
leaves this skill out. No agent's instruction file (`CLAUDE.md` / `AGENTS.md`) is edited for
it. A change to the SKILL.md reaches the agents with the integrator's next copy.

## Trust model
While the agent runs, any process under your UID can read the secrets from the
socket (same as ssh-agent/gpg-agent/op). The dedicated AI-only account bounds the
blast radius: the bw session key can only ever decrypt AI secrets.

## The bw single-account caveat
The bw CLI is single-account. Keep it logged into the AI account only; use the
desktop app/browser for your main vault.

## Remote hosts
Same flow: SSH in, `bw-run <cmd>`, type the master password once per TTL. A command given
to ssh directly needs a terminal for the prompt: `ssh -t <host> bw-run <cmd>`.
Note: this assumes an interactive session to type the password. Fully unattended
cron jobs have no human to unlock, that case would need `bw`'s `--passwordfile`
/ `BW_PASSWORD`, which reintroduces a secret at rest, so it is intentionally not
wired here.
