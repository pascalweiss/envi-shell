#!/usr/bin/env bash
#
# Live test suite for vivctl.
# =============================================================================
#   executables/lib/vivctl/test/run.sh          run everything
#   executables/lib/vivctl/test/run.sh --keep   keep the temp directory afterwards
#
# It starts its own daemon on a throwaway Vivaldi profile in a temp directory, serves the
# pages in site/ from its own local web server, and needs no network. It never touches a
# real profile: VIVCTL_PROFILE and VIVCTL_HOME point into the temp directory, and the lock
# is off (or answered by a script) only for that throwaway daemon. Vivaldi windows appear on
# screen while it runs, about two minutes.
#
# Run it after every Vivaldi update. The Vivaldi calls vivctl relies on are undocumented, and
# a changed one shows up here as a failure instead of as a quietly wrong browser.
# =============================================================================

set -uo pipefail

HERE="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MJS="$HERE/../vivctl.mjs"
KEEP=false; [ "${1:-}" = "--keep" ] && KEEP=true

TMP="$(mktemp -d "${TMPDIR:-/tmp}/vivctl-test.XXXXXX")"
export VIVCTL_PROFILE="$TMP/profile" VIVCTL_HOME="$TMP/home" VIVCTL_AUTH=off
unset VIVCTL_AUTH_BIN VIVCTL_DENY VIVCTL_LEASE_MINUTES
# Start Vivaldi the way the wrapper does, through the responsibility helper.
swiftc -O "$HERE/../own-responsibility.swift" -o "$TMP/own-responsibility" || { echo "build of own-responsibility failed" >&2; exit 1; }
export VIVCTL_SPAWN_BIN="$TMP/own-responsibility"
ERR="$TMP/client-errors.log"
mkdir -p "$VIVCTL_PROFILE" "$TMP/site"; : > "$ERR"

# --- local web server --------------------------------------------------------
cp "$HERE"/site/*.html "$TMP/site/"
python3 -c "import sys;open(sys.argv[1],'w').write('<!doctype html><title>Long</title><body>'+''.join(f'<p>Paragraph {i} '+'lorem ipsum '*20+'</p>' for i in range(2000))+'</body>')" "$TMP/site/long.html"
PORT="$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')"
URL="http://127.0.0.1:$PORT"
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$TMP/site" >/dev/null 2>&1 &
SERVER=$!

# Every call's stderr also lands in ERR, so an internal error (a stack trace rather than a
# user message) counts as a failure even when the end state happens to look right.
v(){ node "$MJS" "$@" 2> >(tee -a "$ERR" >&2); }

cleanup(){
    echo 0 > "$TMP/auth-answer" 2>/dev/null
    v unlock >/dev/null 2>&1; v stop >/dev/null 2>&1
    for _ in $(seq 1 20); do v status >/dev/null 2>&1 || break; sleep 0.5; done
    kill "$SERVER" 2>/dev/null
    if $KEEP; then echo "kept $TMP"; else rm -rf "$TMP"; fi
}
trap cleanup EXIT

pass=0; fail=0; skip=0
check(){ # check NAME EXPECTED-SUBSTRING ACTUAL
    if [[ "$3" == *"$2"* ]]; then pass=$((pass+1)); echo "ok    $1"
    else fail=$((fail+1)); echo "FAIL  $1: wanted [$2] got [${3:0:200}]"; fi
}
check_not(){ # check_not NAME UNWANTED-SUBSTRING ACTUAL
    if [[ "$3" != *"$2"* ]]; then pass=$((pass+1)); echo "ok    $1"
    else fail=$((fail+1)); echo "FAIL  $1: did not want [$2] in [${3:0:200}]"; fi
}
tabid(){ grep -o '[0-9]\{6,\}' | head -1; }
jq_(){ python3 -c "import sys,json;d=json.load(sys.stdin);$1"; }
# one stack as "title|color|sorted tab ids|id prefix", or "none"
stack_of(){ v stacks --json | jq_ "l=[s for s in d if s['title'].lower()=='$1'.lower()];print(l[0]['title']+'|'+l[0]['color']+'|'+' '.join(map(str,sorted(l[0]['tabs'])))+'|'+l[0]['id'][:8] if l else 'none')"; }
size_of(){ stack_of "$1" | cut -d'|' -f3 | wc -w | tr -d ' '; }
group_of(){ v tabs --json | jq_ "print([t.get('group') or 'none' for t in d if t['id']==$1][0])"; }
sorted(){ echo "$@" | tr ' ' '\n' | sort -n | tr '\n' ' ' | sed 's/ $//'; }

echo "== start"
v start >/dev/null
check "daemon ready" "ready" "$(v status)"
# a tab outside every stack, so that closing test tabs never closes the window
KEEPALIVE="$(v open "$URL/second.html?t=keepalive" | tabid)"

echo "== stacks"
check "open as new stack" "stack:" "$(v open "$URL/second.html?t=s1" "$URL/second.html?t=s2" --stack Regress --color teal)"
check "stacks shows it" "teal    Regress" "$(v stacks)"
check "open into stack" "stack:" "$(v open "$URL/second.html?t=s3" --stack regress)"
check "stack has 3 tabs" "3" "$(size_of Regress)"
v title regress "Regress 2" >/dev/null; v color "regress 2" orange >/dev/null
check "rename and recolor" "orange  Regress 2" "$(v stacks)"
v unstack "regress 2" >/dev/null
check_not "unstack" "Regress 2" "$(v stacks)"
v open "$URL/second.html?t=w1" "$URL/second.html?t=w2" --stack Gone >/dev/null; v close-stack gone >/dev/null
check "close-stack" "no stack" "$(v title gone x 2>&1)"
check "one URL cannot create a stack" "give two or more URLs" "$(v open "$URL/second.html?t=x" --stack Missing 2>&1)"
check "unknown color" "unknown color" "$(v color x pink2 2>&1)"

echo "== stacks are never mixed up with the active tab's stack"
v open "$URL/second.html?t=m1" "$URL/second.html?t=m2" --stack "Meeting Notes" --color purple >/dev/null
MN="$(stack_of 'Meeting Notes')"; M1="$(echo "$MN" | cut -d'|' -f3 | cut -d' ' -f1)"
v focus "$M1" >/dev/null
P="$(v open "$URL/second.html?t=plain" | tabid)"
check "plain open: foreign stack unchanged" "$MN" "$(stack_of 'Meeting Notes')"
check "plain open: new tab in no stack" "none" "$(group_of "$P")"
v focus "$M1" >/dev/null
check "open --stack: no error" "stack:" "$(v open "$URL/second.html?t=r1" "$URL/second.html?t=r2" --stack Research --color yellow 2>&1)"
check "open --stack: foreign stack unchanged" "$MN" "$(stack_of 'Meeting Notes')"
check "open --stack: new stack has exactly the new tabs" "Research|yellow|" "$(stack_of Research)"
check "open --stack: two tabs" "2" "$(size_of Research)"
v focus "$M1" >/dev/null; v open "$URL/second.html?t=r3" --stack research >/dev/null
check "join while another stack is active: that stack unchanged" "$MN" "$(stack_of 'Meeting Notes')"
check "join: three tabs, title and color kept" "Research|yellow|" "$(stack_of Research)"
check "join: size" "3" "$(size_of Research)"
v focus "$KEEPALIVE" >/dev/null
v open "$URL/second.html?t=n1" "$URL/second.html?t=n2" --stack New --color green >/dev/null
check "new stack from an unstacked active tab" "2" "$(size_of New)"
v focus "$M1" >/dev/null
A="$(v open "$URL/second.html?t=a" | tabid)"; B="$(v open "$URL/second.html?t=b" | tabid)"
v stack "$A" "$B" --title X --color red >/dev/null
check "stack IDs: foreign stack unchanged" "$MN" "$(stack_of 'Meeting Notes')"
check "stack IDs: exactly these tabs" "X|red|$(sorted "$A" "$B")|" "$(stack_of X)"
C="$(v open "$URL/second.html?t=into" | tabid)"; v stack "$C" --into "meeting notes" >/dev/null
check "--into joins and keeps the title" "Meeting Notes|purple|" "$(stack_of 'Meeting Notes')"
check "--into adds one tab" "3" "$(size_of 'Meeting Notes')"
XID="$(stack_of X | cut -d'|' -f4)"; v stack "$A" "$B" --title X2 >/dev/null
check "same tabs again: renamed" "X2|red|" "$(stack_of X2)"
check "same tabs again: same stack" "$XID" "$(stack_of X2)"
MID="$(stack_of 'Meeting Notes' | cut -d'|' -f4)"; RID="$(stack_of Research | cut -d'|' -f4)"
v stack "$M1" "$(stack_of Research | cut -d'|' -f3 | cut -d' ' -f1)" --title Mix --color blue >/dev/null
check "across stacks: new stack of two" "2" "$(size_of Mix)"
check "across stacks: first old stack keeps id and name" "Meeting Notes|purple|" "$(stack_of 'Meeting Notes')"
check "across stacks: first old stack id" "$MID" "$(stack_of 'Meeting Notes')"
check "across stacks: second old stack id" "$RID" "$(stack_of Research)"

echo "== pages (all in background tabs)"
T="$(v open "$URL/" | tabid)"; FM="$(v open "$URL/form.html" | tabid)"
SH="$(v open "$URL/shadow.html" | tabid)"; FR="$(v open "$URL/frame.html" | tabid)"
H="$(v open "$URL/hostile.html" | tabid)"; K="$(v open "$URL/keys.html" | tabid)"
TD="$(v open "$URL/todo.html" | tabid)"; LG="$(v open "$URL/long.html" | tabid)"
sleep 2
check "read" "Hello vivctl" "$(v read "$T")"
check "elements" "[3] input:password Password" "$(v elements "$T")"
check "query stripped" "second.html?..." "$(v elements "$T")"
v type "$T" 2 Pascal >/dev/null; v click "$T" 4 >/dev/null
check "type and click" "Hello Pascal!" "$(v read "$T")"
check "password refused" "refusing" "$(v type "$T" 3 secret 2>&1)"
check "stale ref" "gone" "$(v click "$T" 99 2>&1)"
check "bad scheme" "only http(s)" "$(v navigate "$T" file:///etc/hosts 2>&1)"
check "checkbox label from <label>" "input:checkbox Agree" "$(v elements "$FM")"
check "select by text" "Blue" "$(v select "$FM" 2 blue)"
check "covered element is not clicked" "is covered by" "$(v click "$FM" 5 2>&1)"
v click "$FM" 5 --force >/dev/null
check "--force clicks from the page" "clicked under the banner" "$(v read "$FM")"
check "click reports a new tab" "newTabs" "$(v click "$FM" 6)"
v type "$FM" 4 "new text" >/dev/null
check "contenteditable" "new text" "$(v read "$FM")"
check "Enter submits the form" "submitted: true" "$(v type "$FM" 1 term --enter)"
check "after submit the tab shows the result" "second.html?..." "$(v tabs | grep "^$FM")"
check "shadow DOM elements" "Shadow button" "$(v elements "$SH")"
v type "$SH" 1 "in the shadow" >/dev/null; v click "$SH" 2 >/dev/null
check "shadow DOM type and click" "Shadow: in the shadow" "$(v read "$SH")"
check "iframe elements" "Frame button" "$(v elements "$FR")"
v type "$FR" 1 "in the frame" >/dev/null; v click "$FR" 2 >/dev/null
check "iframe type and click" "Frame: in the frame" "$(v read "$FR")"
v elements "$H" >/dev/null; v click "$H" 2 >/dev/null
check "hostile page: one click counted once" "1" "$(v read "$H" | tail -1)"
v elements "$TD" >/dev/null
check "keydown handler sees Enter in a background tab" "enter:" "$(v type "$TD" 1 "buy milk" --enter)"
check "keydown handler added the item" "buy milk" "$(v read "$TD")"
v elements "$K" >/dev/null; v type "$K" 1 x >/dev/null
check "key in a background tab is scripted" "via: 'script'" "$(v press "$K" ArrowDown)"
check "scroll" "max:" "$(v scroll "$LG" bottom)"
check "long page truncated" "truncated" "$(v read "$LG")"
check "focus" "{}" "$(v focus "$K")"
v elements "$K" >/dev/null; v type "$K" 1 y >/dev/null
check "key in the front tab is real" "via: 'keyboard'" "$(v press "$K" ArrowDown)"
check "the page saw a trusted key" "trusted=true" "$(v read "$K")"
f="$(v screenshot "$K")"; check "screenshot" "PNG image" "$(file "$f")"
DA="$(v open "$URL/" | tabid)"; DB="$(v open "$URL/" | tabid)"; sleep 1
v elements "$DA" >/dev/null; v type "$DA" 2 AAA >/dev/null; v click "$DA" 4 >/dev/null
check "same page twice: first tab" "Hello AAA!" "$(v read "$DA")"
check "same page twice: second tab" "nothing yet" "$(v read "$DB")"
check "same page twice: titles restored" "Test page" "$(v tabs | grep "^$DB")"
check "navigate" "Page two" "$(v navigate "$T" "$URL/second.html")"
v back "$T" >/dev/null
check "back" "Test page" "$(v read "$T" | head -1)"

echo "== script-driven controls"
W="$(v open "$URL/widgets.html" | tabid)"; sleep 1
EL="$(v elements "$W")"
ref_of(){ echo "$EL" | grep "$1" | head -1 | grep -o '^\[[0-9]*\]' | tr -d '[]'; }
check "pointer tile listed" "div Bestehendes Auto" "$EL"
check "pointer tile listed once, its inner text not" "1" "$(echo "$EL" | grep -c 'Bestehendes Auto')"
check "clickable table row listed" "tr Nachtrag" "$EL"
check "hidden radio: its label is listed" "label Option B" "$EL"
check_not "hidden radio itself is not listed" "input:radio" "$EL"
check_not "plain text is not listed" "Plain text" "$EL"
check_not "element without pointer or handler marker is not listed" "Fixed corner" "$EL"
v click "$W" "$(ref_of 'Bestehendes Auto')" >/dev/null
check "click a pointer tile by ref" "Tile A" "$(v read "$W")"
v click "$W" "$(ref_of 'tr Nachtrag')" >/dev/null
check "click a table row by ref" "Row 2" "$(v read "$W")"
v click "$W" "$(ref_of 'label Option B')" >/dev/null
check "click a hidden radio through its label" "Radio b true" "$(v read "$W")"
v click "$W" --text "Neues Auto" >/dev/null
check "click by text" "Tile B" "$(v read "$W")"
v click "$W" --text "versicherung wechseln" >/dev/null
check "click by text goes to the tile around the text" "Tile A" "$(v read "$W")"
check "click by text: ambiguous text is an error" "matches 2 elements" "$(v click "$W" --text Mehr 2>&1)"
check "click by text: no match" "no visible element" "$(v click "$W" --text "Gibt es nicht" 2>&1)"
check "click --at in a background tab" "at: '80,20'" "$(v click "$W" --at 80,20)"
check "click --at hit the element there" "Fixed hit" "$(v read "$W")"
check "click --at outside the page" "outside the visible page" "$(v click "$W" --at 99999,5 2>&1)"
check "click takes one target" "usage" "$(v click "$W" 1 --text x 2>&1)"
v focus "$W" >/dev/null
check "click --at in the front tab is real" "via: 'mouse'" "$(v click "$W" --at 80,20)"
check "click by text in the front tab is real" "via: 'mouse'" "$(v click "$W" --text "Neues Auto")"
f="$(v screenshot "$W")"; VW="$(v read "$W" | grep -o 'viewport [0-9]*x[0-9]*' | sed 's/viewport //')"
check "page reports its viewport" "x" "$VW"
check "screenshot is one pixel per CSS pixel" "${VW:-unknown}" \
  "$(python3 -c "import struct,sys;d=open(sys.argv[1],'rb').read(24);print('%dx%d'%struct.unpack('>II',d[16:24]))" "$f")"

echo "== top"
B="$(v open "$URL/busy.html" | tabid)"; sleep 1
TOP="$(v top --seconds 2 --json)"
check "top names the busy tab first" "$B" "$(jq_ "print([x.get('tab') for p in d['processes'] for x in p['pages']][0])" <<<"$TOP")"
check "top sees the busy tab working" "busy" "$(jq_ "p=d['processes'][0];print('busy' if p['cpu']>0.2 else p['cpu'])" <<<"$TOP")"
check "top lists the GPU process" "GPU" "$(v top --seconds 1)"
check "top refuses a silly interval" "between 1 and 30" "$(v top --seconds 99 2>&1)"
v close "$B" >/dev/null

echo "== windows and move"
wins(){ v windows --json | jq_ "print(len(d))"; }
win_of(){ v tabs --json | jq_ "print([t['windowId'] for t in d if t['id']==$1][0])"; }
W1="$(v windows --json | jq_ "print(d[0]['id'])")"
check "windows lists one window" "1" "$(wins)"
v open "$URL/second.html?t=mv1" "$URL/second.html?t=mv2" --stack Mover --color teal >/dev/null
MV="$(stack_of Mover)"; MV_TABS="$(echo "$MV" | cut -d'|' -f3)"
out="$(v move --stack mover --to new)"
check "move a stack to a new window" "window:" "$out"
check "now two windows" "2" "$(wins)"
W2="$(v windows --json | jq_ "print([w['id'] for w in d if w['id']!=$W1][0])")"
check "the stack is the same stack in the new window: id, title, color, tabs" "$MV" "$(stack_of Mover)"
check "it did not have to be rebuilt" "none" "$(echo "$out" | grep -q "stacks:" && echo rebuilt || echo none)"
check "the new window holds only the moved tabs" "2" "$(v windows --json | jq_ "print([w['tabs'] for w in d if w['id']!=$W1][0])")"
check "its tabs are in the new window" "$W2" "$(win_of "$(echo "$MV_TABS" | cut -d' ' -f1)")"
v open "$URL/second.html?t=p1" "$URL/second.html?t=p2" "$URL/second.html?t=p3" --stack Partial --color red >/dev/null
PA="$(stack_of Partial)"; P1="$(echo "$PA" | cut -d'|' -f3 | cut -d' ' -f1)"
v move "$P1" --to "$W2" >/dev/null
check "one tab out of a stack: the stack keeps its other tabs and its id" "Partial|red|$(echo "$PA" | cut -d'|' -f3 | cut -d' ' -f2-)|$(echo "$PA" | cut -d'|' -f4)" "$(stack_of Partial)"
check "the moved tab is in no stack" "none" "$(group_of "$P1")"
check "and in the other window" "$W2" "$(win_of "$P1")"
N="$(v tabs --json | jq_ "print(len(d))")"; PA2="$(stack_of Partial)"
check "merge a window into another" "window:" "$(v move --window "$W1" --to "$W2")"
check "a stack moved into an existing window keeps its id" "$PA2" "$(stack_of Partial)"
check "one window left" "1" "$(wins)"
check "no tab lost" "$N" "$(v tabs --json | jq_ "print(len(d))")"
check "stacks survive the merge with their id" "$MV" "$(stack_of Mover)"
check "move needs exactly one source" "exactly one" "$(v move --to new 2>&1)"
check "move needs a target" "--to" "$(v move "$P1" 2>&1)"
check "unknown window" "no window" "$(v move "$P1" --to 12345 2>&1)"
check "window ids are numbers" "not a window id" "$(v move "$P1" --to abc 2>&1)"

echo "== stack keys"
active_in(){ v windows --json | jq_ "print([w['active'] for w in d if w['id']==$1][0])"; }
v open "$URL/second.html?t=ka1" "$URL/second.html?t=ka2" --stack KeysA >/dev/null
v open "$URL/second.html?t=kb1" "$URL/second.html?t=kb2" --stack KeysB >/dev/null
KL="$(v open "$URL/second.html?t=kl" | tabid)"
# A window of its own: the loose tab first, then KeysA and KeysB. A tab moved to the end of a
# window right behind a stack sometimes lands in it, so the loose tab goes in first.
WK="$(v move "$KL" --to new | grep -o 'window: [0-9]*' | grep -o '[0-9]*')"
v move --stack keysa --to "$WK" >/dev/null; v move --stack keysb --to "$WK" >/dev/null
read -r A1 A2 <<<"$(stack_of KeysA | cut -d'|' -f3)"; read -r B1 B2 <<<"$(stack_of KeysB | cut -d'|' -f3)"
check "setup: two stacks of two and a loose tab in the window" "5 2 2 none" \
  "$(v windows --json | jq_ "print([w['tabs'] for w in d if w['id']==$WK][0])") $(size_of KeysA) $(size_of KeysB) $(group_of "$KL")"
v focus "$B2" >/dev/null; v focus "$A1" >/dev/null
v next-stack --window "$WK" >/dev/null
check "next: the next stack, at the tab last active in it" "$B2" "$(active_in "$WK")"
v next-stack --window "$WK" >/dev/null
check "next wraps from the last stack to the first" "$A1" "$(active_in "$WK")"
v previous-stack --window "$WK" >/dev/null
check "previous wraps from the first stack to the last" "$B2" "$(active_in "$WK")"
v focus "$KL" >/dev/null; v next-stack --window "$WK" >/dev/null
check "from a loose tab, next goes to the nearest stack after it" "$A1" "$(active_in "$WK")"
v focus "$KL" >/dev/null; v previous-stack --window "$WK" >/dev/null
check "from a loose tab with no stack before it, previous wraps" "$B2" "$(active_in "$WK")"
v focus "$A2" >/dev/null; v next-stack --window "$WK" >/dev/null; v previous-stack --window "$WK" >/dev/null
check "a stack is re-entered where it was left" "$A2" "$(active_in "$WK")"
check "the answer says whether it switched, nothing about the tabs" "{ switched: true }" "$(v next-stack --window "$WK")"
check "unknown window" "no window" "$(v next-stack --window 12345 2>&1)"

echo "== no window open"
ALL="$(v tabs --json | jq_ "print(' '.join(str(t['id']) for t in d))")"
# shellcheck disable=SC2086
v close $ALL >/dev/null; sleep 2
check "status says no window" "no window open" "$(v status)"
check "tabs is empty, not an error" "[]" "$(v tabs --json)"
check "open brings a window back" "tabs:" "$(v open "$URL/second.html?t=back")"
check "status ready again" "ready" "$(v status)"

echo "== lock, and tabs restored after a restart"
check "stop returns once the daemon is gone" "not running" "$(v stop >/dev/null; v status 2>&1)"
printf '#!/bin/sh\nexit "$(cat "%s")"\n' "$TMP/auth-answer" > "$TMP/auth.sh"; chmod +x "$TMP/auth.sh"
echo 1 > "$TMP/auth-answer"
VIVCTL_AUTH= VIVCTL_AUTH_BIN="$TMP/auth.sh" v start >/dev/null
check "starts locked" "locked" "$(v status)"
for c in "tabs" "windows" "open $URL/" "read 1" "click 1 1" "type 1 1 x" "select 1 1 x" "scroll 1 down" "stack 1 2" "move 1 --to new" "stop"; do
    # shellcheck disable=SC2086
    check "locked: $c" "locked" "$(v $c 2>&1)"
done
check_not "locked: next-stack still works" "locked" "$(v next-stack 2>&1)"
check "refused unlock stays locked" "unlock failed" "$(v unlock 2>&1)"
echo 0 > "$TMP/auth-answer"
check "unlock" "unlocked" "$(v unlock)"

echo "== password unlock"
# The password is read from the terminal only, so these calls get a pseudo terminal from script(1).
vt(){ local input="$1"; shift; { sleep 0.5; printf "$input"; sleep 1; } | script -q /dev/null node "$MJS" "$@" 2>&1 | tr -d '\r'; }
v lock >/dev/null
check "no password set yet" "no vivctl password is set" "$(vt 'x\n' unlock --password)"
check "too short password refused" "at least 10" "$(vt 'short\nshort\n' set-password)"
check "mismatch refused" "differ" "$(vt 'correct horse 1\ncorrect horse 2\n' set-password)"
echo 1 > "$TMP/auth-answer"
check "set-password needs Touch ID" "unlock failed" "$(vt 'correct horse 1\ncorrect horse 1\n' set-password)"
check "refused Touch ID stores nothing" "no vivctl password is set" "$(vt 'x\n' unlock --password)"
echo 0 > "$TMP/auth-answer"
check "set-password" "vivctl password set" "$(vt 'correct horse 1\ncorrect horse 1\n' set-password)"
check "password file is private" "600" "$(stat -f %Lp "$VIVCTL_HOME/password")"
check_not "password not stored in plain" "correct horse" "$(cat "$VIVCTL_HOME/password")"
check "wrong password" "wrong password" "$(vt 'nope nope nope\n' unlock --password)"
check "still locked after a wrong password" "locked" "$(v tabs 2>&1)"
check "right password unlocks" "unlocked" "$(vt 'correct horse 1\n' unlock --password)"
check_not "unlocked by password" "locked" "$(v tabs 2>&1)"
v lock >/dev/null
vt 'nope 1 nope 1\n' unlock --password >/dev/null; vt 'nope 2 nope 2\n' unlock --password >/dev/null
check "third wrong password blocks" "wrong password" "$(vt 'nope 3 nope 3\n' unlock --password)"
check "blocked: even the right password is refused" "too many wrong passwords" "$(vt 'correct horse 1\n' unlock --password)"
check "blocked: Touch ID still unlocks" "unlocked" "$(v unlock)"
check "set-password --remove" "vivctl password removed" "$(v set-password --remove)"
check_not "password file gone" "password" "$(ls "$VIVCTL_HOME")"
check_not "log holds no password" "correct horse" "$(cat "$VIVCTL_HOME/daemon.log")"
U="$(v tabs --json | jq_ "l=[t['id'] for t in d if t['status']=='unloaded'];print(l[0] if l else '')")"
if [ -n "$U" ]; then
    check "restored tab that is not loaded is reported" "not loaded" "$(v read "$U" 2>&1)"
    v reload "$U" >/dev/null; sleep 1
    check_not "reload loads it" "not loaded" "$(v read "$U" 2>&1)"
else
    skip=$((skip+1)); echo "skip  no unloaded tab after the restart (session not restored?)"
fi

internal="$(grep -c 'vivctl: Error' "$ERR")"
if [ "$internal" -gt 0 ]; then
    fail=$((fail+internal)); echo "FAIL  $internal internal error(s):"; grep 'vivctl: Error' "$ERR" | sort | uniq -c
fi
echo "---- $pass passed, $fail failed, $skip skipped"
[ "$fail" -eq 0 ]
