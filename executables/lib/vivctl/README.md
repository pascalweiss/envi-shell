# vivctl

Manage Vivaldi tabs and tab stacks from the command line, so that scripts and coding
agents can organise a browser without anybody clicking.

```
vivctl init                                   once per Mac: create the profile the daemon runs
vivctl start                                  run Vivaldi under the control daemon (locked)
vivctl unlock | lock                          Touch ID opens everything below for 60 minutes
vivctl unlock --password                      the same with the vivctl password, for SSH (see Password over SSH)
vivctl set-password [--remove]                set, change or remove that password, confirmed by Touch ID
vivctl install-app                            the Vivaldi Ctl app for the Dock and as default browser
vivctl open https://a.example https://b.example --stack Research --color blue
vivctl open https://c.example --stack research     add a tab to an existing stack
vivctl stacks                                 list stacks (id, color, title, tab ids)
vivctl title research "Research 2"            rename
vivctl color research green                   grey blue red yellow green pink purple teal orange
vivctl unstack research                       dissolve, keep the tabs
vivctl close-stack research                   close the stack and all its tabs
vivctl tabs [--json]                          every tab with its stack, query and fragment of URLs cut off
vivctl windows [--json]                       every window: id, number of tabs and stacks
vivctl top [--seconds N] [--json]             which tab makes Vivaldi busy: CPU and memory per process (see Top)
vivctl move 123 456 --to <window>|new         move tabs to another window, or a new one
vivctl move --stack research --to new         move a whole stack; it stays a stack
vivctl move --window <a> --to <b>             move every tab of window a into b, which closes a
vivctl next-stack [--window <w>]              activate the next stack, in the last focused window by default
vivctl previous-stack [--window <w>]          the previous one; both work while locked (see Stack keys)
vivctl stop                                   close Vivaldi
```

Pages, like Playwright but through the same daemon (tab ids from `tabs` or `open`):

```
vivctl read TAB [--max N]            title, url and visible text, default 20000 characters
vivctl elements TAB                  clickable and editable elements, numbered
vivctl navigate TAB URL              also: back, forward, reload (reload also loads a hibernated tab)
vivctl click TAB REF [--force]       REF is a number from the last `elements`
vivctl click TAB --text TEXT [--force]  the element showing TEXT; an ambiguous text is an error
vivctl click TAB --at X,Y            a point of the visible page, in screenshot pixels
vivctl type TAB REF TEXT [--enter]   replaces the text of an element, never a password field
vivctl select TAB REF OPTION         choose an option of a <select> by its text or value
vivctl press TAB KEY                 Enter Tab Escape Backspace Space arrows PageUp PageDown Home End
vivctl scroll TAB up|down|top|bottom
vivctl focus TAB                     make it the active tab
vivctl screenshot TAB                PNG of the visible page under ~/.vivctl/shots, one pixel per
                                     CSS pixel (also on Retina), the path is printed
```

There is no `eval`: the page operations are fixed commands like the rest. What they do and why:

- **Scripts run in an isolated world**, like Playwright's utility world: they share the DOM with
  the page but not its JavaScript, so a page that patches `querySelectorAll`, `JSON` or the
  `value` setter neither breaks them nor sees them.
- **Shadow DOM and iframes.** `elements`, `read`, `click` and `type` reach into open shadow roots
  and same-origin iframes. Cross-origin iframes and closed shadow roots stay out of reach.
- **Finding the page behind a tab.** A tab id cannot be mapped to a DevTools target directly, so
  the candidates are the page targets with the tab's URL. A tab that was restored but never
  loaded has a target without a renderer that never answers; each candidate is probed, and the
  wait ends as soon as as many pages answered as Vivaldi reports loaded tabs with that URL. When
  two loaded tabs show the same page, each gets a marker title for a fraction of a second, and
  the one whose marker appears on the tab is it; the titles are restored right after. A tab that
  is not loaded at all is reported at once, `vivctl reload` loads it.
- **Every input is verified, with a fallback.** Vivaldi drops keyboard input to a tab that is not
  in front, so a key or text could vanish while the command reports success. Instead, the page
  side arms a listener before each real input and checks afterwards whether it arrived. If it
  did not, the same input is produced from the page: text is set as the element's value (which
  frameworks like React register as an edit, since the isolated world bypasses their tracking),
  keys are dispatched as events, and Enter in a form submits it, as the browser would have. The
  result says which path was taken (`via: keyboard`, `mouse` or `script`). Scripted keys are
  untrusted events: the page's handlers see them, but browser defaults such as moving focus with
  Tab or scrolling with PageDown do not happen; `focus` the tab first when that matters.
- **What counts as clickable.** `elements` lists what announces itself (links, buttons, form
  fields, the usual ARIA roles, `onclick`), and also what many pages build instead: plain
  elements with a script handler, which only their pointer cursor gives away. So the outermost
  element of a `cursor: pointer` area counts, as do labels, `tabindex >= 0` and the roles
  `radio`, `switch`, `combobox`, `row`, `gridcell` and `treeitem`. An element that wraps a listed
  control or another candidate gives way to it, so a tile and its text, or a label and its
  checkbox, never both get a ref. A checkbox or radio styled away (smaller than 4 pixels or fully
  transparent) is left out, and its label or tile takes the click.
- **Clicking by text.** `click --text` takes the innermost visible elements whose text (or
  `aria-label`, or button value) contains TEXT, exact matches before partial ones, and lifts
  each to the control around it: the nearest announced control or label above it, else the
  outermost pointer area it sits in. Exactly one target is clicked like a ref, aimed and
  verified; two or more are an error that lists them, never a guess.
- **Clicking a point.** `click --at X,Y` is the last resort for what neither of the above
  reaches. The coordinates are CSS pixels of the visible page, the pixels of a `screenshot`,
  which is why screenshots are taken at that scale. The result names what was hit. Mind that a
  screenshot shows everything on the page, personal data included.
- **Clicks are aimed.** Before a click, the element is scrolled into view and the point is hit
  tested: if something else is on top (a cookie banner, a modal), the command names it and does
  not click; `--force` clicks the element from the page anyway. The result reports tabs the
  click opened (`newTabs`) and the URL the tab navigated to.
- **Waiting.** After an action the command returns once a navigation it started has finished
  loading, so the next command sees the new page.

A stack is addressed by its title (case-insensitive) or by the first 8 or more characters of
its id. A stack needs two tabs, so a stack is created by `open` with two or more URLs or by
`stack` with two or more tab ids.

Stacks only ever get the tabs that were asked for, and a stack nobody named is never renamed:

- `open` takes its new tabs out of any stack right away. Vivaldi opens a tab next to the active
  one and, when that one is in a stack, puts the new tab into it, so without this a plain
  `open` would grow somebody else's stack, and `open --stack Name` would take over that stack
  and rename it.
- `open --stack Name` joins `Name` if it exists, otherwise it creates a stack of exactly the
  new tabs.
- `stack ID...` makes exactly these tabs one stack. Tabs that sit in another stack leave it,
  and that stack keeps its other tabs, its id, title and color. If the tabs already are exactly
  one stack, that stack is kept and only gets the new title or color. `stack ID... --into Name`
  adds them to `Name` instead.
- Before a title or color is set, the resulting stack is checked to hold exactly the expected
  tabs. If it does not, the command fails and nothing is renamed.

## How it works

Vivaldi's tab stacks live in the browser's own UI, which is a web page
(`window.html`) with private extension APIs (`vivaldi.tabsPrivate.*`). They are not part of
the Chrome Extensions API, so the only way in from outside is the Chrome DevTools Protocol.

`vivctl start` spawns a small daemon. The daemon starts Vivaldi with
`--remote-debugging-pipe`, attaches to the UI page over that pipe, and serves a fixed set of
operations on a unix socket. Every other `vivctl` command is a client of that socket.

The pipe alone counts as automation to Chromium: every page then sees `navigator.webdriver`
set to `true`, and captchas and bot managers (reCAPTCHA, Cloudflare, Akamai) refuse such a
browser or answer "Access Denied". The daemon therefore also passes
`--disable-blink-features=AutomationControlled`, which keeps the pipe and clears the flag.
While a page command (`click`, `read`, ...) runs, a debugger session is attached to that tab,
which very aggressive detection could still notice; between commands nothing is attached.

Verified against Vivaldi 8.3 (8.3.4191.44). 8.3 dropped the `target-is-tab` tweak; the calls below are the ones Vivaldi's own UI makes since then. The calls it relies on:

| Purpose | Call |
|---|---|
| create a stack | `tabsPrivate.move({tabIds: [first, ...others], target: <id of the first tab>, tweaks: ["do-not-reparent","create-new-group"]})`, which returns the new `group` |
| add a tab | `tabsPrivate.move({tabIds, target: <stack id>, windowId, tweaks: ["do-not-reparent","on","create-group","below"]})`, as a drop onto the stack |
| title, color | `tabsPrivate.setGroupProperties({groupExtId, groupTitle, groupColor})`, colors are `color1` to `color9` |
| dissolve | `tabsPrivate.unstack(groupId)` |
| take tabs out of their stack | `tabsPrivate.move({tabIds, target: "last", tweaks: ["ungroup","untile"]})`, which is what Vivaldi's own "Remove from stack" does; only the moved tabs change |
| read | `vivExtData` of each tab: `group`, `fixedGroupTitle`, `groupColor` |

These are undocumented. A Vivaldi update can change them; the symptom is an operation that
fails or silently does nothing, and the first place to look is `bundle.js` in
`Vivaldi Framework.framework/Resources/vivaldi/`.

Passing `"create-group"` for a tab that is already in a stack makes Vivaldi build a new stack
and tear the old one apart, which is why only the first join carries it, and why a tab is taken
out with `"ungroup"` before it starts a new stack.

## The profile

Chromium ignores `--remote-debugging-*` when the profile is its default directory, so the
daemon needs a profile of its own. `VIVCTL_PROFILE` points at it, default
`~/Library/Application Support/Vivaldi-Ctl`.

Once per Mac, with Vivaldi quit:

```bash
vivctl init
```

It copies Vivaldi's own profile (`VIVCTL_SOURCE_PROFILE`, default
`~/Library/Application Support/Vivaldi`) without its caches, then removes the sync identity
from the copy (the `sync` block in `Default/Preferences` and the `Sync Data` directory).
Otherwise the copy would be the same sync device as the original and its changes would flow
back. It refuses to run while Vivaldi has the source profile open, and it never overwrites an
existing `Vivaldi-Ctl`.

Do not carry a profile from one Mac to another instead: cookies and saved passwords are
encrypted with the "Vivaldi Safe Storage" key of that Mac's keychain, so the copy would open
logged out and without readable passwords. Run `vivctl init` on each Mac.

The copy is a snapshot and does not follow later changes in the original.

## Threat model

An open DevTools interface gives whoever can reach it full control of the browser: every page,
every logged-in session, every cookie. That is why this tool does not use the usual
`--remote-debugging-port`:

- **No network port.** The pipe is two inherited file descriptors. Only the daemon, which
  spawned Vivaldi, holds them. No other local process and no web page can connect.
- **A whitelist, not CDP.** The socket accepts a closed set of operations. Caller input
  reaches Vivaldi only as JSON parameters to fixed code, never as code. Tab ids must be
  integers, stack ids UUIDs, colors come from a fixed list, and URLs must be `http` or
  `https`, so `javascript:` and `chrome:` are refused. An agent using `vivctl` cannot read
  cookies, run scripts or reach other processes. It can read the visible text of pages,
  navigate, click and type (see below).
- **Socket permissions.** `~/.vivctl` is `0700` and the socket `0600`, so only your own user
  reaches it.
- **A lock with a lease.** The daemon starts locked. Until `vivctl unlock` has passed a Touch ID
  check (password as the fallback on a Mac without the sensor), it answers only `status`,
  `unlock`, `lock` and the two stack keys, so neither a script nor an agent can touch the
  browser unnoticed: the sheet is the consent. A pass opens the daemon for `VIVCTL_LEASE_MINUTES` (default 60) and it
  locks again by itself. The check is run by the daemon, which spawns `touchid.swift`
  (compiled on first use, cached by checksum like `docscan`), so a client cannot claim a
  success it did not get. `VIVCTL_AUTH=off` removes the lock; a daemon without the helper
  refuses to start rather than run unlocked.
- **A password for SSH, of its own.** The Touch ID sheet appears on the Mac's screen, which a
  session over SSH cannot see, so `vivctl unlock --password` opens the same lease with a
  password. It is vivctl's own, not the login password: that one also opens `sudo` and the
  keychain and should not pass through a Node daemon. Details below.
- **URLs without secrets.** `tabs` returns the origin and path only; a query or fragment shows
  as `?...` and `#...`. Magic links and reset tokens usually live there. A token in the path
  (`/reset/<token>`) and a revealing page title are not caught.

### Password over SSH

`vivctl set-password` asks for a password twice (at least 10 characters) and then for Touch ID,
so it is set at the Mac. The daemon keeps only an scrypt hash (random salt, N=2^15, r=8, p=1)
in `~/.vivctl/password`, mode `0600`. `vivctl unlock --password` then opens the lease from any
terminal, an SSH session included:

- **Typed, never passed.** The client reads the password from the controlling terminal with the
  echo off, never from an argument (`ps` would show it), an environment variable or stdin. A
  caller without a terminal, which is how a coding agent runs commands, is refused before
  anything is sent.
- **Checked by the daemon.** The client sends the password over the `0600` socket and the
  daemon compares the hash in constant time, so, as with Touch ID, a client cannot claim a
  success. Neither the password nor the hash reaches the log.
- **Guessing is slow.** Checks run one at a time. After 3 wrong passwords in a row the daemon
  refuses every password, the right one too, for 5 minutes; Touch ID keeps working.
- **Changing it takes Touch ID.** `set-password` and `set-password --remove` always run a fresh
  Touch ID check, also during a lease, so whoever holds a lease cannot set a password of their
  own and keep the browser.

What it does not change: a process running as you can replace the hash file, just as it can set
`VIVCTL_AUTH=off`. The password is the consent of the person typing it, so an agent never asks
for it and never takes it in a chat.

**Pages are the largest exposure.** `read` and `screenshot` put the content of any open tab,
logged-in ones included, into whoever called them, and with `navigate`, `click` and `type` an
agent can act in your sessions. The consequences:

- Page text is untrusted data. A page can contain instructions aimed at the agent, and an agent
  that reads it while it can also navigate and type is the target of such an attack. Nothing in
  the tool can tell an instruction from content; the agent skill says so, and that is all there is.
- Personal data in a tab (banking, payslips) ends up in the transcript if it is read.
  `VIVCTL_DENY` takes a comma separated list of host suffixes (`bank.example,example.org`)
  whose pages the page commands refuse and `navigate` will not open. It is empty by default.
- `type` refuses password fields on purpose, so that a secret never has to pass through the model.
- Everything is behind the Touch ID lock, and the lease is the window in which all of this works.

What remains: while unlocked, `vivctl tabs` returns titles and URL paths of everything open and
any process running as you can call the socket. The lock lives inside the daemon, so a process
that attaches a debugger to the daemon gets past it and holds the pipe, which is full browser
control. Nothing here defends against an attacker who already runs as you. A Vivaldi that was not started by `vivctl start` has no
pipe and cannot be controlled; start it with `vivctl start` instead. Vivaldi launched a
second time on the same profile hands over to the running instance and exits, which leaves a
daemon without a browser (see `~/.vivctl/daemon.log`).

## Stack keys

`vivctl next-stack` and `previous-stack` activate the next or previous stack of a window in tab
bar order, wrapping around at both ends. Loose tabs are skipped: from a tab outside every stack
the step goes to the nearest stack on that side. A stack is entered at the tab last active in it
(Chromium's `lastAccessed`).

They exist for keyboard shortcuts, which Vivaldi has none of for stacks. A browser extension
cannot provide them on its own, because Vivaldi hands a tab's stack (`vivExtData`) only to its
own UI and never to an extension. So an extension takes the key press and relays it through a
native messaging host to the socket, and the daemon, which sees the stacks, does the step.

**Both work while locked.** A shortcut that stops working whenever the lease runs out is no
shortcut, and the exposure is small: the answer is only whether the step switched, never which
tab, so the most a caller can do is change which stack is active. They still queue behind other
tab operations, unlike `ping`, `unlock` and `lock`.

## The Vivaldi Ctl app

Vivaldi's own Dock icon, and every link while Vivaldi is the default browser, open its default
profile, which has no control channel. `vivctl install-app` builds a small app,
`~/Applications/Vivaldi Ctl.app`, to use in their place: put it in the Dock instead of Vivaldi's
icon and pick it as the default web browser (System Settings, Desktop & Dock). It always lands in
the Vivaldi that vivctl runs:

| Situation | What the app does |
|---|---|
| clicked, vivctl not running | `vivctl start` |
| clicked, vivctl running | brings that Vivaldi to the front, or opens a window when none is open |
| a link, vivctl not running | `vivctl start`, then hands the link over |
| a link, vivctl running | hands the link over |
| Vivaldi runs on the profile without vivctl | asks whether to restart it under vivctl, never quits it unasked |

Handing a link over starts the Vivaldi binary with the same `--user-data-dir`; Chromium passes
the URL to the running instance and the second process exits, so this needs neither the control
channel nor Touch ID. Whether a window is open comes from `vivctl status`, which counts minimized
windows and those on another Space; the window server's own list is no help, since Chromium keeps
invisible windows there. The app quits once it is done.

The source is `launcher.swift`; `install-app` compiles it, writes the paths it needs (the vivctl
wrapper, `VIVCTL_PROFILE`, `VIVCTL_HOME`, the Vivaldi binary) into its `Info.plist`, signs it ad
hoc and registers it with LaunchServices. `vivctl start` and `status` warn when the installed app
was built from an older `launcher.swift`; run `install-app` again then. `VIVCTL_APP_DIR`,
`VIVCTL_APP_NAME` and `VIVCTL_APP_ID` change where it goes and what it is called, which the tests
use to build a variant that cannot be mistaken for the real one.

## Local network

macOS asks every app for permission before it reaches devices on the home network (Privacy &
Security, Local Network), and decides for the "responsible" process, which a child inherits from
its parent. Started by the daemon, Vivaldi would answer to node, and macOS can block node while
Vivaldi itself is allowed: pages on the home network then fail with `ERR_ADDRESS_UNREACHABLE`,
only the router stays reachable, and no switch in System Settings changes it.

So the daemon starts Vivaldi through `own-responsibility.swift`, which disclaims responsibility
and execs Vivaldi in place (same pid, same pipe). Vivaldi then answers for itself, and its own
switch under Local Network is the one that counts. The wrapper builds the helper next to the
Touch ID helper; if that fails, it says so and Vivaldi starts directly, which works everywhere
except on the local network. `daemon.log` notes a direct start.

## Top

`vivctl top` measures for 3 seconds (`--seconds 1` to `30`) and prints every Vivaldi process,
busiest first, with the tabs it runs. The tab marked `*` is an active one.

```
Vivaldi: 74.3% CPU over 3s (100% = one core)

    CPU    MEM PID    WHAT
  70.8%   160M 66425  1350167823 Busy  http://127.0.0.1:8765/busy.html
   1.9%   409M 61442  Vivaldi UI
   0.5%   142M 66518  1350167822 Calm  http://127.0.0.1:8765/calm.html (main thread 0.4%)
                      1350167824 Calm  http://127.0.0.1:8765/calm.html (main thread 0.0%)
   0.3%   178M 61429  GPU (drawing, video, animations)
```

Chromium's task manager API (`chrome.processes`) does not exist in Vivaldi's UI page, and CDP
names no process for a tab. What CDP has is `SystemInfo.getProcessInfo`, the CPU time so far of
every process, and `Performance.getMetrics` on a page, whose `ProcessTime` is the CPU time so far
of the renderer the page runs in. Read in the same moment they are the same number, which is how
a page finds its process. Then:

- **CPU is the whole process**, workers and iframes of the same site included, the way Activity
  Monitor counts it; 100% is one core. A tab in a renderer of its own is the whole story.
- **Tabs of one site often share a renderer.** Then each tab also shows how busy its own main
  thread was, which tells them apart (it is time spent in tasks, not CPU time, so it can exceed
  the process figure).
- **A renderer without a page** runs an extension, a service worker, or an iframe of another
  site; which one, CDP does not say. A busy one of those and a quiet page next to it is an ad or
  an embedded player.
- **A busy GPU process** is drawing: video, animations, WebGL, usually in a visible tab.
- **Memory** is the resident size from `ps`, which counts shared pages once per process.
- Tabs that are not loaded (hibernated) have no renderer and do not appear.
- Two tabs with the same URL and title cannot be told apart and may come out swapped.

`top` reads titles and URL paths like `tabs` and nothing of the pages themselves, so it stays
behind the lock like every other command.

## Moving between windows

`move` uses the call behind Vivaldi's own "Move to window" (`tabsPrivate.move` with target `-1`,
the end of the target window), with all tabs in one call. Three things it takes care of:

- A stack whose tabs change windows together keeps its group: same id, title, color and tabs.
  A stack that is split on the way, even for a moment, loses it, which is why a new window is
  opened empty first (with Vivaldi's start page, closed again afterwards) instead of around the
  first tab (`chrome.windows.create({tabId})` splits the stack). Should Vivaldi drop a group
  anyway, the stack is rebuilt with its title and color, and only then gets a new id.
- A stack never ends up split across two windows: tabs taken out of a stack whose other tabs
  stay behind leave it first. The stack that stays keeps its id, title and color, unless only
  one tab is left, which is no stack anymore.
- Moving the last tabs out of a window closes it, and with it the window's UI page, so the move
  runs on the background page, like `close`.

`move --window a --to b` is how two windows become one, the same thing Vivaldi's "merge all
windows" does for each window.

## No window open

On macOS Vivaldi keeps running when its last window is closed. Its window UI is gone then, but
its background page (`main.html`) stays. `vivctl status` says so, `tabs` and `stacks` answer
with an empty list, and `open` asks the background page to open a window first
(`chrome.windows.create`), so it works as usual. Closing tabs also runs on the background page:
closing the last tab takes the window and its UI page with it, and a call running there would
never return.

## Testing

```bash
executables/lib/vivctl/test/run.sh          # about two minutes, Vivaldi windows appear
executables/lib/vivctl/test/run.sh --keep   # keep the temp directory with profile and logs
```

The suite starts its own daemon on a throwaway profile in a temp directory and serves the pages
in `test/site/` from its own local web server, so it needs no network and never touches a real
profile. It covers stacks (including the cases where the active tab sits in another stack),
every page command in background and front tabs, shadow DOM, iframes, a hostile page that
patches globals, the windowless state, the stack keys, the lock (answered by a script instead of
Touch ID) and tabs that are restored but not loaded. Run it after every Vivaldi update: the calls vivctl
relies on are undocumented, and a changed one shows up there as a failure.

## Files

- `vivctl.mjs`: the entry point, plain Node without dependencies; the code behind it is split
  by responsibility:
  - `common.mjs`: configuration, errors, input validation, the socket request
  - `client.mjs`: the command line, `start` and `init`
  - `daemon.mjs`: starts Vivaldi on the pipe and serves the socket
  - `lock.mjs`: the lock and its lease: Touch ID, or the vivctl password
  - `ops.mjs`: the whitelist of operations, the only way anything reaches the browser
  - `browser.mjs`: CDP over the pipe, calls into Vivaldi's UI pages
  - `pages.mjs`: the web page behind a tab, and input that is verified to arrive
  - `usage.mjs`: CPU and memory per process and tab, for `top`
  - `ui-scripts.mjs`, `page-scripts.mjs`: the fixed code that runs in Vivaldi's UI page and in
    web pages
- `touchid.swift`: the Touch ID check, exit code 0 only if the owner authenticated
- `launcher.swift`: the Vivaldi Ctl app, built by `vivctl install-app`
- `own-responsibility.swift`: starts Vivaldi as its own responsible process (Local Network)
- `../../macbin/vivctl`: the wrapper that finds Node (also through nvm) and runs it
- `test/run.sh`, `test/site/`: the live test suite and its pages
- `~/.vivctl/`: socket and `daemon.log`
