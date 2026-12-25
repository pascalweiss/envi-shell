#!/usr/bin/env bash

# ======================================================== #
# ========= Run Command With Bitwarden Secrets =========== #
# ======================================================== #
#
# Wrapper that injects secrets from a dedicated (AI-only) Bitwarden vault into
# any command. Uses a background agent (ssh-agent pattern) to hold the secrets
# in memory. Secrets are NEVER written to disk.
#
# Cross-platform: pure bash + bw + python3. By default the
# unlock is `bw unlock` with the master password on the CLI, identical on macOS
# and Linux, so this runs unchanged on headless Linux servers (no biometrics).
# On macOS you can opt into Touch ID unlock (see `bw-run --setup-touchid` and
# keychain-touchid.swift): the master password is stored in the login Keychain and
# released only after a fingerprint check, replacing the password prompt.
#
# Usage (exposed system-wide as the `bw-run` executable in executables/bin):
#   bw-run <command> [args...]
#   bw-run --password <command> [args...]   (skip Touch ID, type the master password)
#   bw-run --if-unlocked <command> [args...] (never unlock: exit 77 while locked)
#   bw-run --is-unlocked                    (exit 0 unlocked, 1 locked; no dialog)
#   bw-run --agent-status                   (the same in words, always exit 0)
#   bw-run --stop-agent
#   bw-run --setup-touchid | --remove-touchid | --touchid-status   (macOS)
#
# How it works:
#   1. First call: `bw unlock` (you authenticate ONCE via master password, or via
#      Touch ID on macOS if set up), then each reference in $BW_ENV_FILE is
#      resolved via `bw get`. The resulting secrets are handed to a background
#      agent that holds them in memory. The BW session key lives only in this
#      shell process and is discarded immediately after.
#   2. Subsequent calls: secrets are read from the agent via a Unix socket
#      (no master password, no `bw`, no disk).
#   3. Agent auto-exits after the TTL (BW_SECRET_AGENT_TTL, default 1h).
#
# Several callers that find the vault locked share one unlock: the first one holds
# a lock while it asks, the others wait for it and then use its agent.
#
# On disk (NO secrets):
#   - <runtime-dir>/.bw-secret-agent.sock   (Unix socket, filesystem entry only)
#   - <runtime-dir>/.bw-secret-agent.pid    (PID number only)
#   - <runtime-dir>/.bw-secret-agent.lock   (always empty, held during an unlock)
#   runtime-dir = $XDG_RUNTIME_DIR (Linux) or $TMPDIR (macOS) or /tmp
#
# Prerequisites:
#   - Bitwarden CLI (bw) and python3
#   - Logged in to the AI-only account ONCE:  bw login <email>
#     (the bw CLI is single-account; keep it logged into the AI vault only)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BW_ENV_FILE="${BW_ENV_FILE:-$SCRIPT_DIR/bw-env}"
AGENT_SCRIPT="$SCRIPT_DIR/secret-agent.py"
AGENT_TTL="${BW_SECRET_AGENT_TTL:-3600}" # 1 hour default
KEYCHAIN_HELPER="$SCRIPT_DIR/keychain-touchid.swift"
TOUCHID_RACE="$SCRIPT_DIR/touchid-race.py"
RESOLVE_REFS="$SCRIPT_DIR/resolve-refs.py"

# Touch ID unlock (macOS only): store the master password in the login Keychain,
# release it only after a Touch ID check, so unlocking needs a fingerprint instead
# of typing the master password each TTL. Opt-in via `bw-run --setup-touchid`.
#   auto  = use it when a password has been stored (default; no-op until set up)
#   true  = same as auto (kept for symmetry)
#   false = never use it (always prompt for the master password)
: "${BW_TOUCHID_ENABLED:=auto}"
# Backstop timeout (seconds) for the Touch ID sheet. When you choose Touch ID at
# the unlock prompt and then neither tap nor cancel, the sheet is dismissed after
# this many seconds and it falls back to the master password.
: "${BW_TOUCHID_TIMEOUT:=30}"
# Headless Touch ID: when bw-run is invoked WITHOUT a controlling terminal (a
# script or coding agent, which has no keyboard for the keypress escape), still
# pop a bare Touch ID sheet on the Mac so a local human can unlock by tapping the
# sensor. `true` enables it; with the default `false` such a call ends with exit
# code 77, because without a terminal nobody can answer a password prompt. Set to
# `true` in config/envi_env on a Mac you sit at; leave `false` on machines you
# only reach over SSH (else an agent there would pop a sheet nobody can tap).
: "${BW_TOUCHID_HEADLESS:=false}"
# Set by the leading `--password` flag: skip Touch ID for this run and go straight
# to the master-password prompt (over SSH, where nobody can tap the sensor).
BW_FORCE_PASSWORD=false

# Prefer XDG_RUNTIME_DIR (Linux: tmpfs, per-user, short path — ideal for sockets),
# then TMPDIR (macOS), then /tmp. Short paths matter: AF_UNIX caps at ~104 chars.
RUNTIME_DIR="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}"
RUNTIME_DIR="${RUNTIME_DIR%/}"
SOCK_PATH="$RUNTIME_DIR/.bw-secret-agent.sock"
PID_PATH="$RUNTIME_DIR/.bw-secret-agent.pid"
LOCK_PATH="$RUNTIME_DIR/.bw-secret-agent.lock"
# How long a caller waits for the unlock another one has started (seconds). Longer
# than the Touch ID sheet plus `bw unlock` and `bw sync` take together.
: "${BW_UNLOCK_WAIT:=120}"
# Exit code for "the vault is locked and this call does not unlock it" (EX_NOPERM).
EXIT_LOCKED=77

# ~~~~~~~~~~~~~~~~~~~~~~ Helpers ~~~~~~~~~~~~~~~~~~~~~~ #

die() { echo "Error: $*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
Usage: bw-run [--password | --if-unlocked] <command> [args...]

Options:
  --if-unlocked     Run the command only if the vault is unlocked already. While it
                    is locked, open no dialog and end with exit code 77
  --password        Unlock with the master password, skip Touch ID (for SSH);
                    combine: bw-run --password true | --password --shell
  --shell           Open a shell with the secrets loaded (use $VAR directly)
  --is-unlocked     Exit 0 if the vault is unlocked, 1 if not. Never opens a dialog
  --agent-status    Say whether the agent is running (always exits 0)
  --stop-agent      Stop the background secret agent (wipes secrets from memory)
  --setup-touchid   (macOS) store the master password behind Touch ID for unlock
  --remove-touchid  (macOS) remove the Touch ID stored master password
  --touchid-status  (macOS) show whether Touch ID unlock is active
  -h, --help        Show this help
  --                End of the options, the command follows
USAGE
}

usage_error() { { echo "Error: $*"; echo; usage; } >&2; exit 2; }

# End without having run anything, because the vault is locked. $1: why this call did
# not unlock it. $2: false when Touch ID cannot work, so that it is not recommended.
refuse_locked() {
  {
    echo "bw-run: the vault is locked${1:+ ($1)}. The command was not run."
    if [ "${2:-true}" = true ]; then
      echo "The user unlocks it with 'bw-run true' (Touch ID, at the Mac) or, in a"
      echo "terminal and over SSH (ssh -t), with 'bw-run --password true'."
    else
      echo "The user unlocks it in a terminal with 'bw-run --password true'."
    fi
  } >&2
  exit "$EXIT_LOCKED"
}

# Print the PID of the agent for this socket, or fail. Comparing the command line
# keeps a recycled PID from a stale PID file from passing for the agent.
agent_pid() {
  local pid cmd
  pid=$(cat "$PID_PATH" 2>/dev/null) || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  cmd=$(ps -ww -p "$pid" -o command= 2>/dev/null) || return 1
  [[ "$cmd" == *"secret-agent.py $SOCK_PATH $PID_PATH"* ]] || return 1
  echo "$pid"
}

# True when the agent is alive and can be reached. It never connects: an agent
# started by an older version ends when a client hangs up early.
agent_is_running() { [ -S "$SOCK_PATH" ] && agent_pid >/dev/null; }

# True with a controlling terminal, where a person can type the master password.
has_terminal() { ( : </dev/tty ) 2>/dev/null; }

# `lock take` (without waiting) or `lock drop`, on the lock file open as fd 9. Exit 3:
# another caller holds it. flock belongs to the open file, so it outlives the python
# process, is shared with subshells, and ends when the last holder of the fd is gone.
lock() {
  python3 -c '
import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_UN if sys.argv[1] == "drop" else fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(3)
' "$1" 2>/dev/null
}

# Take the unlock lock or wait until the vault is unlocked, at most BW_UNLOCK_WAIT
# seconds. Sets LOCK_RESULT to `free` (got the lock at once), `waited` (another caller
# asked for an unlock meanwhile) or `busy` (that caller is still asking).
LOCK_RESULT=""
wait_for_lock() {
  local rc deadline=$((SECONDS + 10#$BW_UNLOCK_WAIT))
  LOCK_RESULT=free
  while true; do
    rc=0; lock take || rc=$?
    [ "$rc" -ne 0 ] || return 0
    [ "$rc" -eq 3 ] || die "cannot lock $LOCK_PATH"
    if [ "$LOCK_RESULT" = free ]; then
      echo "Another bw-run is unlocking the vault, waiting for it..." >&2
    fi
    LOCK_RESULT=waited
    # Unlocked in another way than by the holder of the lock (`--password`).
    if agent_is_running; then return 0; fi
    if [ "$SECONDS" -ge "$deadline" ]; then LOCK_RESULT=busy; return 0; fi
    sleep 0.5
  done
}

# ~~~~~~~~~~~~~~~~ Touch ID unlock (macOS) ~~~~~~~~~~~~~~~ #

# `bw status` costs a full bw (Node) cold start (~2-3s) and is consulted more than
# once per unlock (account email for Touch ID, plus the login check). Run it at
# most once per process and cache the raw JSON; every consumer parses this string.
# Safe to cache: the only field that changes on unlock is `status`, which is read
# before unlocking anyway; the account email is unlock-invariant.
_BW_STATUS_JSON=""
bw_status_json() {
  if [ -z "$_BW_STATUS_JSON" ]; then
    _BW_STATUS_JSON=$(bw status 2>/dev/null || true)
  fi
  printf '%s' "$_BW_STATUS_JSON"
}

# Keychain account = the bw account email, so the stored password is scoped to the
# exact account the CLI is logged into (fixed label fallback if bw is unavailable).
bw_account_email() {
  local email
  email=$(bw_status_json \
    | python3 -c "import json,sys;print(json.load(sys.stdin).get('userEmail') or '')" 2>/dev/null) || email=""
  [ -n "$email" ] && printf '%s' "$email" || printf '%s' "bw-master"
}

# True when Touch ID unlock should be attempted for this run. Memoized: it is
# called from both the banner and unlock_session, and each swift launch costs ~1s.
# Biometric availability itself is NOT probed here (that also costs a swift launch);
# the `get` path checks it and falls back to a password prompt if unavailable.
_TOUCHID_CACHE=""
touchid_should_use() {
  case "$_TOUCHID_CACHE" in yes) return 0 ;; no) return 1 ;; esac
  if _touchid_should_use; then _TOUCHID_CACHE=yes; return 0; fi
  _TOUCHID_CACHE=no; return 1
}
_touchid_should_use() {
  [ "$(uname -s)" = "Darwin" ] || return 1
  case "$BW_TOUCHID_ENABLED" in false|0|no|off) return 1 ;; esac
  command -v swift >/dev/null 2>&1 || return 1
  [ -f "$KEYCHAIN_HELPER" ] || return 1
  # Only engage once a password has actually been stored for this account.
  swift "$KEYCHAIN_HELPER" check "$(bw_account_email)" >/dev/null 2>&1 || return 1
  return 0
}

# Obtain a bw session key. On macOS with Touch ID configured, run the Python helper
# that shows the sheet and races the fingerprint against a keypress: place your
# finger to unlock (no keyboard), or press any key to abort to the master password
# (the only escape over SSH). On a tap the helper prints the stored master password
# on stdout (exit 0); anything else (keypress / cancel / timeout) falls back to
# `bw unlock`'s prompt. The helper owns the terminal (no-echo, and it flushes
# typed-ahead), so nothing typed can leak into the password prompt. With no
# controlling terminal (agent/script) the helper skips Touch ID unless
# BW_TOUCHID_HEADLESS=true, in which case it shows a bare sheet the local user can
# tap. Without a terminal the password prompt is not started, because nobody could
# answer it. The prompt has no time limit, so the lock is dropped before it: one left
# open in a forgotten pane must not keep every other caller from asking. Writes the
# raw session key to stdout; diagnostics to stderr.
unlock_session() {
  local account pw session reason="no fingerprint, and no terminal to ask for the password" touchid=true
  if [ "$BW_FORCE_PASSWORD" != true ] && touchid_should_use && command -v python3 >/dev/null 2>&1; then
    account=$(bw_account_email)
    if pw=$(python3 "$TOUCHID_RACE" "$KEYCHAIN_HELPER" "$account" "$BW_TOUCHID_TIMEOUT" "$BW_TOUCHID_HEADLESS") && [ -n "$pw" ]; then
      if session=$(BW_MASTER_PW="$pw" bw unlock --passwordenv BW_MASTER_PW --raw 2>/dev/null); then
        unset pw
        printf '%s' "$session"
        return 0
      fi
      unset pw
      echo "warning: stored master password did not unlock (rotated?)." >&2
      echo "         Re-run 'bw-run --setup-touchid' to update it." >&2
      reason="the stored master password is not valid, and no terminal to ask for it"
      touchid=false
    fi
  fi
  has_terminal || refuse_locked "$reason" "$touchid"
  lock drop || true
  bw unlock --raw
}

setup_touchid() {
  [ "$(uname -s)" = "Darwin" ] || die "Touch ID unlock is macOS-only."
  command -v swift >/dev/null 2>&1 || die "swift not found. Install Xcode Command Line Tools: xcode-select --install"
  command -v bw >/dev/null 2>&1 || die "Bitwarden CLI (bw) not found."
  [ -f "$KEYCHAIN_HELPER" ] || die "keychain helper not found at $KEYCHAIN_HELPER"
  swift "$KEYCHAIN_HELPER" canauth >/dev/null 2>&1 || die "No biometrics available (Touch ID not set up on this Mac)."

  local account; account=$(bw_account_email)
  echo "Setting up Touch ID unlock for the Bitwarden vault (account: $account)." >&2
  echo "Your master password is stored in the login Keychain and released only after" >&2
  echo "a Touch ID check. Enter it once now." >&2
  local pw
  printf 'Master password: ' >&2
  read -rs pw; echo >&2
  [ -n "$pw" ] || die "empty password — nothing stored."

  # Verify it actually unlocks before storing anything.
  if ! BW_MASTER_PW="$pw" bw unlock --passwordenv BW_MASTER_PW --raw >/dev/null 2>&1; then
    unset pw
    die "That password did not unlock the vault — nothing stored."
  fi
  if ! printf '%s' "$pw" | swift "$KEYCHAIN_HELPER" store "$account"; then
    unset pw
    die "Failed to store the password in the Keychain."
  fi
  unset pw
  echo "✓ Stored. 'bw-run' will now unlock via Touch ID on this Mac." >&2
  echo "  Disable per-machine with BW_TOUCHID_ENABLED=false; remove with 'bw-run --remove-touchid'." >&2
}

remove_touchid() {
  [ "$(uname -s)" = "Darwin" ] || die "Touch ID unlock is macOS-only."
  [ -f "$KEYCHAIN_HELPER" ] || die "keychain helper not found at $KEYCHAIN_HELPER"
  local account; account=$(bw_account_email)
  if swift "$KEYCHAIN_HELPER" delete "$account" >/dev/null 2>&1; then
    echo "✓ Removed the stored master password ($account)." >&2
  else
    echo "No stored master password to remove ($account)." >&2
  fi
}

touchid_status() {
  if [ "$(uname -s)" != "Darwin" ]; then echo "Touch ID unlock: unsupported (not macOS)"; return; fi
  local account bio stored
  account=$(bw_account_email)
  bio="no";    swift "$KEYCHAIN_HELPER" canauth >/dev/null 2>&1 && bio="yes"
  stored="no"; swift "$KEYCHAIN_HELPER" check "$account" >/dev/null 2>&1 && stored="yes"
  echo "Touch ID unlock (macOS):"
  echo "  BW_TOUCHID_ENABLED           = $BW_TOUCHID_ENABLED"
  echo "  biometrics available         = $bio"
  echo "  password stored for account  = $stored ($account)"
  echo "  headless unlock (no-TTY)     = $BW_TOUCHID_HEADLESS (agent/script pops a bare sheet if true)"
  echo "  sheet timeout (BW_TOUCHID_TIMEOUT) = ${BW_TOUCHID_TIMEOUT}s"
  if touchid_should_use; then
    echo "  -> next unlock: Touch ID sheet (tap to unlock, or press any key for the password)"
  else
    echo "  -> next unlock: master-password prompt"
  fi
}

# Resolve one .bw-env reference to its value. All kinds except totp are extracted
# locally from a single pre-fetched `bw list items` dump ($3, on stdin to the
# helper), so the whole file costs ONE `bw` spawn instead of one per line. totp
# must be computed from its seed, so it still calls `bw get totp`.
# Supported reference syntax (right-hand side of each .bw-env line):
#   password:<item>        -> the item's login password   (also the default, no prefix)
#   username:<item>        -> the item's login username
#   totp:<item>            -> bw get totp <item>           (computed, not extracted)
#   notes:<item>           -> the item's notes
#   field:<name>:<item>    -> custom field <name> of <item>
# <item> may be an item name or an item ID.
resolve_one() {
  local ref="$1" session="$2" items_json="$3"
  local kind rest

  if [[ "$ref" == *:* ]]; then
    kind="${ref%%:*}"
    rest="${ref#*:}"
  else
    kind="password"
    rest="$ref"
  fi

  case "$kind" in
    totp)
      BW_SESSION="$session" bw get totp "$rest"
      ;;
    password|username|notes|field)
      printf '%s' "$items_json" | python3 "$RESOLVE_REFS" "$kind" "$rest"
      ;;
    *)
      die "unknown reference kind '$kind' in .bw-env (use password|username|totp|notes|field)"
      ;;
  esac
}

# Unlock Bitwarden (master password prompt) and resolve all secrets to JSON.
# Neither a secret nor the session key may be an argument of a command, because every
# user of the machine can read arguments with `ps`: they go through stdin, or through
# the environment where `bw` offers nothing else.
resolve_secrets_json() {
  echo "" >&2
  echo "=== Bitwarden Secret Agent ===" >&2
  if [ "$BW_FORCE_PASSWORD" != true ] && touchid_should_use; then
    echo "Unlocking the AI vault." >&2
  else
    echo "Unlocking the AI vault. Enter your master password when prompted." >&2
  fi
  echo "==============================" >&2
  echo "" >&2

  # Fail early if not logged in (reads the cached `bw status`, no extra spawn).
  local status
  status=$(bw_status_json | python3 -c "import json,sys;print(json.load(sys.stdin).get('status',''))" 2>/dev/null || echo "")
  if [ "$status" = "unauthenticated" ] || [ -z "$status" ]; then
    die "bw is not logged in. Run once: bw login <ai-account-email>"
  fi

  # Unlock once (Touch ID on macOS if configured, else master-password prompt).
  # Capture the session key on stdout; any prompt goes to the tty / GUI.
  local session
  local rc=0
  session=$(unlock_session) || rc=$?
  [ "$rc" -ne "$EXIT_LOCKED" ] || exit "$EXIT_LOCKED"   # already explained
  [ "$rc" -eq 0 ] || die "bw unlock failed (wrong master password?)"
  [ -n "$session" ] || die "bw unlock returned an empty session key"
  # After a password prompt: callers that come during the sync wait for this unlock.
  lock take || true

  echo "Syncing vault and fetching secrets (a few seconds)..." >&2

  # Refresh the local vault cache so newly-added items are visible. Best-effort:
  # if offline, keep going with whatever is cached rather than failing the run.
  if ! BW_SESSION="$session" bw sync >/dev/null 2>&1; then
    echo "warning: bw sync failed (offline?) — using cached vault" >&2
  fi

  # Fetch the whole (AI-only) vault ONCE; every non-totp reference is then
  # extracted locally by resolve_one, instead of spawning `bw get` per secret.
  local all_items
  if ! all_items=$(BW_SESSION="$session" bw list items 2>/dev/null); then
    die "bw list items failed (session invalid or vault locked?)"
  fi

  local json="{"
  local first=true

  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue      # skip comments
    [[ -z "${line// /}" ]] && continue               # skip blank lines

    local var_name="${line%%=*}"
    local secret_ref="${line#*=}"
    var_name="${var_name//[[:space:]]/}"                       # trim ws
    secret_ref="${secret_ref#"${secret_ref%%[![:space:]]*}"}"  # ltrim ws

    local value
    if ! value=$(resolve_one "$secret_ref" "$session" "$all_items" 2>&1); then
      die "Failed to resolve $var_name ($secret_ref) from Bitwarden: $value"
    fi
    [ -n "$value" ] || die "Resolved an empty value for $var_name ($secret_ref)"

    value=$(printf '%s' "$value" | python3 -c '
import json, sys
print(json.dumps(sys.stdin.buffer.read().decode("utf-8", "surrogateescape")))')

    if [ "$first" = true ]; then first=false; else json+=","; fi
    json+="\"$var_name\":$value"
  done < "$BW_ENV_FILE"

  json+="}"

  unset session all_items   # drop the session key + vault dump from this shell
  echo "$json"
}

start_agent() {
  local secrets_json
  secrets_json=$(resolve_secrets_json)
  # Somebody may have unlocked meanwhile (`--password` does not wait for the lock).
  if agent_is_running; then return 0; fi
  # The agent outlives this script, so it must not inherit the lock (fd 9).
  echo "$secrets_json" | python3 "$AGENT_SCRIPT" "$SOCK_PATH" "$PID_PATH" "$AGENT_TTL" >&2 9>&-
}

# Unlock the vault, so that callers who need it at the same time cause one dialog.
unlock_vault() {
  local terminal=false
  if has_terminal; then terminal=true; fi
  [[ "$BW_UNLOCK_WAIT" =~ ^[0-9]+$ ]] || die "BW_UNLOCK_WAIT is a number of seconds, not '$BW_UNLOCK_WAIT'"
  { exec 9>>"$LOCK_PATH"; } 2>/dev/null || die "cannot open the lock file $LOCK_PATH"

  if [ "$BW_FORCE_PASSWORD" = true ]; then
    # Typed in the caller's own terminal, so it never waits for a sheet that is
    # open on a Mac out of reach.
    [ "$terminal" = true ] || refuse_locked "--password needs a terminal"
  else
    wait_for_lock
  fi

  if ! agent_is_running; then
    # The dialog of the other caller was not answered. Without a terminal, asking
    # again would show one dialog after the other, once per waiting session.
    if [ "$terminal" = false ] && [ "$LOCK_RESULT" != free ]; then
      refuse_locked "another call asked for the unlock and did not get it"
    fi
    start_agent
  fi
  exec 9>&-   # never pass the lock on to the command
}

load_from_agent() {
  local secrets_json entry key
  if ! secrets_json=$(python3 "$AGENT_SCRIPT" --query "$SOCK_PATH"); then
    # The agent reached its TTL between the check and the query.
    [ "$BW_IF_UNLOCKED" = false ] || refuse_locked
    die "the secret agent did not answer, run the command again"
  fi

  # NUL ends an entry, the one character no variable can hold, so a value may have
  # line breaks. `%%=*` and `#*=` split at the first "=" and keep all others.
  while IFS= read -r -d '' entry; do
    key="${entry%%=*}"
    if [[ ! "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      echo "Error: invalid env var name '$key' — skipping" >&2
      continue
    fi
    export "$key=${entry#*=}"
  done < <(printf '%s' "$secrets_json" | python3 -c '
import json, sys
for name, value in json.load(sys.stdin).items():
    sys.stdout.buffer.write(f"{name}={value}\0".encode("utf-8", "surrogateescape"))')
}

# End the agent of this socket and nothing else, and remove what a dead one left.
stop_agent() {
  local pid
  if pid=$(agent_pid) && kill "$pid" 2>/dev/null; then
    echo "Agent stopped (PID $pid)"
  else
    echo "Agent was not running"
  fi
  rm -f "$SOCK_PATH" "$PID_PATH"
}

# ~~~~~~~~~~~~~~~~~~~~~~~ Main ~~~~~~~~~~~~~~~~~~~~~~~~ #

run_shell=false
# Exported by --if-unlocked, so that a bw-run inside the command does not unlock either.
: "${BW_IF_UNLOCKED:=false}"
if_unlocked_option=false
# Every word that starts with a dash is an option of bw-run or an error. Taking an
# unknown one for a command would open the unlock dialog for a typo.
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)        usage; exit 0 ;;
    --is-unlocked)
      if agent_is_running; then echo "unlocked"; exit 0; fi
      echo "locked"; exit 1
      ;;
    --agent-status)
      if agent_is_running; then
        echo "Agent running (PID $(cat "$PID_PATH" 2>/dev/null), socket $SOCK_PATH)"
      else
        echo "Agent not running"
      fi
      exit 0
      ;;
    --stop-agent)     stop_agent; exit 0 ;;
    --setup-touchid)  setup_touchid; exit 0 ;;
    --remove-touchid) remove_touchid; exit 0 ;;
    --touchid-status) touchid_status; exit 0 ;;
    # Only changes how a locked vault is unlocked; with the agent already running it
    # is a no-op. `bw unlock` reads the password from the terminal, never from argv.
    --password)       BW_FORCE_PASSWORD=true; shift ;;
    --if-unlocked)    if_unlocked_option=true; shift ;;
    # Drop into an interactive shell with the secrets loaded, so you can use $VAR
    # directly without wrapping every command in bash -c '...'.
    --shell)          run_shell=true; shift ;;
    --)               shift; break ;;
    -*)               usage_error "unknown option '$1'" ;;
    *)                break ;;
  esac
done
case "${1:-}" in -*) usage_error "'$1' is not a command" ;; esac
if [ "$BW_FORCE_PASSWORD" = true ]; then
  [ "$if_unlocked_option" = false ] || usage_error "--password unlocks and --if-unlocked never does, use one of them"
  BW_IF_UNLOCKED=false   # asked for by name, which counts more than an inherited mode
elif [ "$if_unlocked_option" = true ]; then
  export BW_IF_UNLOCKED=true
fi
if [ "$run_shell" = false ] && [ -z "${1:-}" ]; then
  usage
  exit 1
fi

if [ "$BW_IF_UNLOCKED" = true ] && ! agent_is_running; then refuse_locked; fi

# Validate prerequisites
command -v bw &> /dev/null || die "Bitwarden CLI (bw) not found. Install: brew install bitwarden-cli"
command -v python3 &> /dev/null || die "Python 3 not found."
[ -f "$BW_ENV_FILE" ] || die "bw-env file not found at $BW_ENV_FILE (copy bw-env.example to bw-env and edit it)"

# Ensure agent is running (start if needed), then run the command with secrets
if ! agent_is_running; then
  unlock_vault
fi
load_from_agent

if [ "$run_shell" = true ]; then
  exec "${SHELL:-/bin/bash}"
else
  exec "$@"
fi
