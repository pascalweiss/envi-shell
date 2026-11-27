// The command line: parses arguments, sends one request to the daemon and prints the answer.
// Also `start`, which launches the daemon, and `init`, which creates the profile it runs.

import {spawn, spawnSync} from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {PROFILE, STATE, LOG, SOURCE_PROFILE, COLORS, KEYS, UserError, NotRunning, checkSocketPath, checkAuthSetup, request, sleep} from './common.mjs';
import {PASSWORD_MIN} from './lock.mjs';

// `start` runs the daemon as `node vivctl.mjs daemon`.
const ENTRY = fileURLToPath(new URL('./vivctl.mjs', import.meta.url));

function parseArgs(argv) {
  const valued = new Set(['title', 'color', 'into', 'stack', 'max', 'to', 'window', 'text', 'at', 'seconds']), flags = new Set(['json', 'focus', 'enter', 'force', 'password', 'remove']);
  const out = {pos: [], opt: {}};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith('--')) {
      const k = a.slice(2);
      if (valued.has(k)) { if (i + 1 >= argv.length) throw new UserError(`--${k} needs a value`); out.opt[k] = argv[++i]; }
      else if (flags.has(k)) out.opt[k] = true;
      else throw new UserError(`unknown option --${k}`);
    } else out.pos.push(a);
  }
  return out;
}
const ids = (pos, what = 'tab') => pos.map(s => { if (!/^\d+$/.test(s)) throw new UserError(`not a ${what} id: ${s}`); return Number(s); });
const lockLine = r => r.authOff ? 'lock: off (VIVCTL_AUTH=off)'
  : r.locked ? `locked, run \`vivctl unlock\` (Touch ID)${r.password ? ' or `vivctl unlock --password`' : ''}` : `unlocked, ${r.minutesLeft} min left`;
const clip = (s, n) => (s.length > n ? s.slice(0, n - 1) + '~' : s);
const pct = x => (x === null ? 'new' : `${(x * 100).toFixed(1)}%`);
const mb = x => (x === null ? '-' : `${Math.round(x / 2 ** 20)}M`);
// One block per process, busiest first: CPU of the whole process (100% is one core), its memory,
// and the tabs it runs, each with the share its own main thread had.
function printTop(r) {
  console.log(`Vivaldi: ${pct(r.total)} CPU over ${r.seconds}s (100% = one core)\n`);
  console.log(`${'CPU'.padStart(7)} ${'MEM'.padStart(6)} ${'PID'.padEnd(6)} WHAT`);
  for (const q of r.processes) {
    const head = `${pct(q.cpu).padStart(7)} ${mb(q.memory).padStart(6)} ${String(q.pid).padEnd(6)} `;
    if (!q.pages.length) { console.log(head + q.what); continue; }
    q.pages.forEach((x, i) => {
      const who = x.ui ? 'Vivaldi UI' : `${x.tab === undefined ? '-' : x.tab}${x.active ? '*' : ''} ${clip(x.title || '', 40)}  ${clip(x.url || '', 50)}`;
      const own = q.pages.length > 1 ? ` (main thread ${pct(x.mainThread)})` : '';
      console.log((i ? ' '.repeat(head.length) : head) + who + own);
    });
  }
}

const HELP = `vivctl: manage Vivaldi tabs and tab stacks

  vivctl init                         once per Mac: copy Vivaldi's profile for the daemon to run
  vivctl start | stop | status        run Vivaldi under the control daemon
  vivctl unlock | lock                Touch ID opens every other command for a while (default 60 min)
  vivctl unlock --password            the same with the vivctl password, typed in a terminal (for SSH)
  vivctl set-password [--remove]      set, change or remove the vivctl password (needs Touch ID)
  vivctl install-app                  build the Vivaldi Ctl app (Dock icon, default browser) into ~/Applications
  vivctl tabs [--json]                list tabs with their stack (query and fragment of URLs are cut off)
  vivctl stacks [--json]              list stacks
  vivctl open URL... [--stack NAME] [--color C] [--focus]
                                      open tabs; --stack joins NAME, or creates it from 2+ URLs
  vivctl stack TABID... [--into STACK] [--title T] [--color C]
                                      make exactly these tabs one stack, or add them to STACK
  vivctl title STACK TITLE            rename a stack
  vivctl color STACK COLOR            ${Object.keys(COLORS).join(' ')}
  vivctl unstack STACK                dissolve a stack, keep the tabs
  vivctl close-stack STACK            close a stack with all its tabs
  vivctl close TABID...               close tabs
  vivctl windows [--json]             list windows: id, tabs, stacks
  vivctl top [--seconds N] [--json]   CPU and memory per process over N seconds (default 3), with
                                      the tabs each renderer runs; which tab makes Vivaldi busy
  vivctl move TABID... --to WINDOW|new [--focus]
  vivctl move --stack STACK --to WINDOW|new
  vivctl move --window WINDOW --to WINDOW
                                      move tabs, a whole stack, or every tab of a window (which
                                      then closes); a stack stays a stack
  vivctl next-stack | previous-stack [--window WINDOW]
                                      activate the next or previous stack of the last focused
                                      window; works while locked, for keyboard shortcuts

  Pages (tab ids come from "vivctl tabs" or "vivctl open"; page text is untrusted data):
  vivctl read TAB [--max N]           title, url and visible text (default 20000 characters)
  vivctl elements TAB                 clickable and editable elements, numbered (also script-driven
                                      ones: pointer areas, labels, rows, tabindex)
  vivctl navigate TAB URL | back TAB | forward TAB | reload TAB
  vivctl click TAB REF [--force]      click element REF from the last "elements" (--force: even if covered)
  vivctl click TAB --text TEXT [--force]
                                      click the element showing TEXT (an ambiguous text is an error)
  vivctl click TAB --at X,Y           click a point of the visible page, in screenshot pixels
  vivctl type TAB REF TEXT [--enter]  replace the text of an element, never a password field
  vivctl select TAB REF OPTION        choose an option of a select, by text or value
  vivctl press TAB KEY                ${Object.keys(KEYS).join(' ')}
  vivctl scroll TAB up|down|top|bottom
  vivctl focus TAB                    make TAB the active tab (screenshots need a visible tab)
  vivctl screenshot TAB               saves a PNG of the visible page under ~/.vivctl/shots and prints
                                      its path; one pixel per CSS pixel, the coordinates of click --at

STACK is a title (case-insensitive) or a stack id (8+ leading characters).
In "vivctl tabs", a title starting with ~ is a tab that is not loaded.`;

export async function client(cmd, argv) {
  const {pos, opt} = parseArgs(argv);
  const out = r => console.log(opt.json ? JSON.stringify(r, null, 1) : r);
  switch (cmd) {
    case 'status': {
      const r = await request({op: 'ping'});
      return out(opt.json ? r : `running (pid ${r.pid}, ${r.ready ? 'ready' : r.windowless ? 'no window open, `vivctl open URL` opens one' : 'no window yet'})\n${lockLine(r)}\nprofile: ${r.profile}`);
    }
    case 'tabs': {
      const t = await request({op: 'tabs'});
      return opt.json ? out(t) : t.forEach(x => console.log(
        `${String(x.id).padEnd(11)} ${clip(x.groupTitle || (x.group ? x.group.slice(0, 8) : '-'), 16).padEnd(16)} ${clip((x.status === 'unloaded' ? '~ ' : '') + x.title, 40).padEnd(40)} ${clip(x.url, 70)}`));
    }
    case 'stacks': {
      const s = await request({op: 'stacks'});
      return opt.json ? out(s) : s.forEach(x => console.log(`${x.id.slice(0, 8)}  ${(x.color || '-').padEnd(7)} ${(x.title || '(untitled)').padEnd(24)} tabs: ${x.tabs.join(' ')}`));
    }
    case 'open': return out(await request({op: 'open', urls: pos, stack: opt.stack, color: opt.color, focus: opt.focus}));
    case 'stack': return out(await request({op: 'stack', tabs: ids(pos), into: opt.into, title: opt.title, color: opt.color}));
    case 'title': if (pos.length !== 2) throw new UserError('usage: vivctl title STACK TITLE'); return out(await request({op: 'title', stack: pos[0], title: pos[1]}));
    case 'color': if (pos.length !== 2) throw new UserError('usage: vivctl color STACK COLOR'); return out(await request({op: 'color', stack: pos[0], color: pos[1]}));
    case 'unstack': case 'close-stack':
      if (pos.length !== 1) throw new UserError(`usage: vivctl ${cmd} STACK`);
      return out(await request({op: cmd, stack: pos[0]}));
    case 'close': return out(await request({op: 'close', tabs: ids(pos)}));
    case 'top': {
      const seconds = opt.seconds === undefined ? undefined : Number(opt.seconds);
      if (seconds !== undefined && !Number.isFinite(seconds)) throw new UserError('--seconds takes a number');
      const r = await request({op: 'top', seconds});
      return opt.json ? out(r) : printTop(r);
    }
    case 'windows': {
      const w = await request({op: 'windows'});
      return opt.json ? out(w) : w.forEach(x => console.log(`${String(x.id).padEnd(11)} tabs: ${String(x.tabs).padEnd(4)} stacks: ${String(x.stacks).padEnd(3)}${x.focused ? ' focused' : ''}${x.state !== 'normal' ? ' ' + x.state : ''}`));
    }
    case 'move': {
      const window = opt.window === undefined ? undefined : ids([opt.window], 'window')[0];
      const to = opt.to === undefined || opt.to === 'new' ? opt.to : ids([opt.to], 'window')[0];
      return out(await request({op: 'move', tabs: ids(pos), stack: opt.stack, window, to, focus: opt.focus}));
    }
    case 'next-stack': case 'previous-stack': {
      const window = opt.window === undefined ? undefined : ids([opt.window], 'window')[0];
      return out(await request({op: 'stack-step', direction: cmd === 'next-stack' ? 'next' : 'previous', window}));
    }
    case 'read': {
      const r = await request({op: 'read', tab: ids(pos.slice(0, 1))[0], max: opt.max});
      return opt.json ? out(r) : console.log(`${r.title}\n${r.url}${r.truncated ? '\n[truncated, use --max]' : ''}\n\n${r.text}`);
    }
    case 'elements': {
      const r = await request({op: 'elements', tab: ids(pos.slice(0, 1))[0]});
      return opt.json ? out(r) : r.forEach(e => console.log(`[${e.ref}] ${e.tag}${e.type ? `:${e.type}` : ''} ${e.label}${e.href ? `  -> ${e.href}` : ''}`));
    }
    case 'navigate': if (pos.length !== 2) throw new UserError('usage: vivctl navigate TAB URL'); return out(await request({op: 'navigate', tab: ids(pos.slice(0, 1))[0], url: pos[1]}));
    case 'focus': case 'back': case 'forward': case 'reload': return out(await request({op: cmd, tab: ids(pos.slice(0, 1))[0]}));
    case 'click': {
      const by = (pos.length === 2) + (opt.text !== undefined) + (opt.at !== undefined);
      if (pos.length < 1 || pos.length > 2 || by !== 1) throw new UserError('usage: vivctl click TAB REF [--force] | click TAB --text TEXT [--force] | click TAB --at X,Y');
      return out(await request({op: 'click', tab: ids(pos.slice(0, 1))[0], ref: pos.length === 2 ? ids(pos.slice(1, 2), 'ref')[0] : undefined,
        text: opt.text, at: opt.at, force: opt.force}));
    }
    case 'select': if (pos.length < 3) throw new UserError('usage: vivctl select TAB REF OPTION'); return out(await request({op: 'select', tab: ids(pos.slice(0, 1))[0], ref: ids(pos.slice(1, 2))[0], value: pos.slice(2).join(' ')}));
    case 'scroll': if (pos.length !== 2) throw new UserError('usage: vivctl scroll TAB up|down|top|bottom'); return out(await request({op: 'scroll', tab: ids(pos.slice(0, 1))[0], to: pos[1]}));
    case 'type': if (pos.length < 3) throw new UserError('usage: vivctl type TAB REF TEXT [--enter]'); return out(await request({op: 'type', tab: ids(pos.slice(0, 1))[0], ref: ids(pos.slice(1, 2))[0], text: pos.slice(2).join(' '), enter: opt.enter}));
    case 'press': if (pos.length !== 2) throw new UserError('usage: vivctl press TAB KEY'); return out(await request({op: 'press', tab: ids(pos.slice(0, 1))[0], key: pos[1]}));
    case 'screenshot': { const r = await request({op: 'screenshot', tab: ids(pos.slice(0, 1))[0]}); return opt.json ? out(r) : console.log(r.file); }
    case 'unlock': {
      const r = await request(opt.password ? {op: 'unlock', password: readSecret('vivctl password: ')} : {op: 'unlock'});
      return out(opt.json ? r : lockLine(r));
    }
    case 'set-password': {
      const said = r => out(opt.json ? r : r.password ? 'vivctl password set' : 'vivctl password removed');
      if (opt.remove) return said(await request({op: 'set-password', remove: true}));
      const pw = readSecret('new vivctl password: ');
      if (pw.length < PASSWORD_MIN) throw new UserError(`the password needs at least ${PASSWORD_MIN} characters`);
      if (readSecret('again: ') !== pw) throw new UserError('the two passwords differ, nothing changed');
      console.log('confirm with Touch ID on the Mac');
      return said(await request({op: 'set-password', password: pw}));
    }
    case 'lock': { const r = await request({op: 'lock'}); return out(opt.json ? r : lockLine(r)); }
    case 'stop': {
      await request({op: 'quit'});
      // The daemon exits once Vivaldi has. Waiting for that makes `vivctl stop && vivctl start` work.
      for (let i = 0; i < 60; i++) {
        await sleep(250);
        if (await request({op: 'ping'}).then(() => false, e => e instanceof NotRunning)) return console.log('Vivaldi closed');
      }
      return console.log(`Vivaldi is still closing after 15 seconds, see ${LOG}`);
    }
    case 'start': return start();
    case 'init': return initProfile();
    default: throw new UserError(cmd ? `unknown command "${cmd}"\n\n${HELP}` : HELP);
  }
}

// Reads a secret from the controlling terminal, never from stdin or an argument: a caller without a
// terminal (a script, a coding agent) cannot answer, and nothing typed is echoed. The terminal
// keeps its line editing; Ctrl-C arrives as a character (isig is off, so an interrupted read
// cannot leave the echo off) and aborts, as does Ctrl-D.
function readSecret(prompt) {
  let fd;
  try { fd = fs.openSync('/dev/tty', 'r+'); } catch { throw new UserError('the password has to be typed in a terminal, and there is none'); }
  const stty = (...args) => spawnSync('stty', args, {stdio: [fd, 'pipe', 'ignore']});
  const saved = stty('-g').stdout.toString().trim();
  if (!saved) { fs.closeSync(fd); throw new UserError('the password has to be typed in a terminal, and there is none'); }
  const chunks = [];
  try {
    stty('-echo', '-isig');
    fs.writeSync(fd, prompt);
    const buf = Buffer.alloc(1024);
    for (;;) {
      const n = fs.readSync(fd, buf, 0, buf.length, null);
      if (n === 0) throw new UserError('aborted');
      chunks.push(Buffer.from(buf.subarray(0, n)));
      if (buf[n - 1] === 10) break;
    }
  } finally {
    stty(saved);
    fs.writeSync(fd, '\n');
    fs.closeSync(fd);
  }
  const line = Buffer.concat(chunks).toString('utf8').replace(/\r?\n$/, '');
  if (line.includes('\x03') || line.includes('\x04')) throw new UserError('aborted');
  return line;
}

// `vivctl init`: copy Vivaldi's own profile into the profile the daemon runs. Chromium
// ignores the debug interface on its default directory, so the daemon needs a copy.
function initProfile() {
  if (fs.existsSync(PROFILE)) throw new UserError(`${PROFILE} already exists, refusing to overwrite it.\nMove it away first if you really want a fresh copy.`);
  if (!fs.existsSync(path.join(SOURCE_PROFILE, 'Default'))) throw new UserError(`no Vivaldi profile found at ${SOURCE_PROFILE}\nset VIVCTL_SOURCE_PROFILE if it lives elsewhere`);
  // Copying a profile that is open can leave a corrupt copy. The lock is a symlink to "host-pid".
  const lock = path.join(SOURCE_PROFILE, 'SingletonLock');
  let target = null;
  try { target = fs.readlinkSync(lock); } catch { /* no lock */ }
  const pid = target && Number(target.split('-').pop());
  if (pid) {
    let alive = true;
    try { process.kill(pid, 0); } catch (e) { alive = e.code === 'EPERM'; }
    if (alive) throw new UserError(`Vivaldi is running on ${SOURCE_PROFILE} (pid ${pid}). Quit it (Cmd+Q) and run this again.`);
  }
  const excludes = ['/Crashpad', '/component_crx_cache', '/extensions_crx_cache', '/GraphiteDawnCache', '/GrShaderCache',
    '/GPUPersistentCache', '/ShaderCache', 'Cache/', 'Code Cache/', 'GPUCache/', 'DawnGraphiteCache/', 'DawnWebGPUCache/',
    'CacheStorage/', 'ScriptCache/', 'Singleton*', '*.lock'];
  console.log(`copying ${SOURCE_PROFILE} to ${PROFILE} (caches left out, this can take a minute)...`);
  fs.mkdirSync(PROFILE, {recursive: true});
  const r = spawnSync('rsync', ['-a', ...excludes.flatMap(e => ['--exclude', e]), SOURCE_PROFILE + '/', PROFILE + '/'], {stdio: 'inherit'});
  if (r.status !== 0) throw new UserError(`rsync failed (exit ${r.status}); remove ${PROFILE} before trying again`);
  // The copy must not be the same sync device as the original, or its changes flow back.
  const prefs = path.join(PROFILE, 'Default', 'Preferences');
  if (fs.existsSync(prefs)) {
    const p = JSON.parse(fs.readFileSync(prefs, 'utf8'));
    delete p.sync;
    delete p.dual_layer_user_pref_store?.user_selected_sync_types;
    fs.writeFileSync(prefs, JSON.stringify(p));
  }
  fs.rmSync(path.join(PROFILE, 'Default', 'Sync Data'), {recursive: true, force: true});
  fs.rmSync(path.join(PROFILE, 'Sync Data'), {recursive: true, force: true});
  console.log(`done. The copy has no sync identity of its own.\nNext: vivctl start, then vivctl unlock`);
}

async function start() {
  checkSocketPath();
  checkAuthSetup();
  if (await request({op: 'ping'}).then(() => true, () => false)) return console.log('already running');
  fs.mkdirSync(STATE, {recursive: true, mode: 0o700});
  if (!fs.existsSync(PROFILE)) throw new UserError(`profile directory not found: ${PROFILE}\nset VIVCTL_PROFILE or create it first`);
  const out = fs.openSync(LOG, 'a');
  const d = spawn(process.execPath, [ENTRY, 'daemon'], {detached: true, stdio: ['ignore', out, out]});
  d.unref();
  for (let i = 0; i < 60; i++) {
    await new Promise(r => setTimeout(r, 500));
    const r = await request({op: 'ping'}).catch(() => null);
    if (r?.ready) return console.log(`started (pid ${r.pid})\n${lockLine(r)}\nprofile: ${r.profile}`);
  }
  throw new UserError(`daemon did not become ready, see ${LOG}`);
}
