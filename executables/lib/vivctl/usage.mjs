// Resource usage per tab, for `vivctl top`: which tab makes Vivaldi busy.
//
// Chromium's task manager API (chrome.processes) does not exist in Vivaldi's UI, and CDP names no
// process id for a target. What CDP does have: SystemInfo.getProcessInfo, the cumulative CPU time
// of every process, and Performance.getMetrics on a page, whose ProcessTime is the cumulative CPU
// time of the renderer that page runs in. Read in the same instant, the two are the same number,
// so a page is matched to its renderer by that value. CPU is then the growth of cpuTime over a
// sampling interval: a whole process, workers and same-site iframes included, the way Activity
// Monitor counts it. TaskDuration, the time the page's own main thread was busy, tells apart
// tabs that share one renderer.

import {execFile} from 'node:child_process';
import {promisify} from 'node:util';
import {UserError, sleep, stripUrl} from './common.mjs';

const run = promisify(execFile);
// Two cumulative CPU times this close are taken as the same process. The two reads are a few
// milliseconds apart, and a renderer rarely gains this much in that time.
const MATCH_S = 0.02;
const KIND = {browser: 'Vivaldi itself (browser process)', GPU: 'GPU (drawing, video, animations)',
  'network.mojom.NetworkService': 'network', 'storage.mojom.StorageService': 'storage',
  'audio.mojom.AudioService': 'audio'};

// Resident memory per pid in bytes, from ps. Missing pids (a process that just exited) are absent.
async function residentBytes(pids) {
  if (!pids.length) return {};
  const {stdout} = await run('ps', ['-o', 'pid=,rss=', '-p', pids.join(',')]).catch(e => ({stdout: e.stdout || ''}));
  return Object.fromEntries(stdout.trim().split('\n').filter(Boolean).map(l => l.trim().split(/\s+/).map(Number))
    .map(([pid, kb]) => [pid, kb * 1024]));
}

export function usageOps({cdp, listTabs}) {
  // Attach to every page and UI target that answers. A restored tab that was never loaded has a
  // target but no renderer and never answers, so each one gets a short timeout.
  async function attachAll() {
    const {targetInfos} = await cdp('Target.getTargets');
    const wanted = targetInfos.filter(t => t.type === 'page' || t.type === 'app');
    const got = await Promise.all(wanted.map(async t => {
      const sessionId = (await cdp('Target.attachToTarget', {targetId: t.targetId, flatten: true}).catch(() => ({}))).sessionId;
      if (!sessionId) return null;
      try { await cdp('Performance.enable', {}, sessionId, 1500); return {target: t, sessionId}; } catch {
        cdp('Target.detachFromTarget', {sessionId}).catch(() => {});
        return null;
      }
    }));
    return got.filter(Boolean);
  }
  const metrics = s => cdp('Performance.getMetrics', {}, s.sessionId, 1500)
    .then(r => Object.fromEntries(r.metrics.map(m => [m.name, m.value])), () => null);
  // Pages and processes read back to back, so that ProcessTime and cpuTime describe one moment.
  const sample = async sessions => {
    const [m, p] = await Promise.all([Promise.all(sessions.map(metrics)), cdp('SystemInfo.getProcessInfo')]);
    return {at: Date.now(), metrics: m, procs: p.processInfo};
  };

  // Tabs are matched to page targets by URL and title, each tab used once. Two tabs with the same
  // URL and title are indistinguishable here and may come out swapped, which changes nothing.
  function matchTabs(sessions, tabs) {
    const free = tabs.filter(t => t.status !== 'unloaded');
    return sessions.map(s => {
      if (s.target.type === 'app') return {ui: true};
      const i = free.findIndex(t => t.url === s.target.url && t.title === s.target.title);
      const j = i >= 0 ? i : free.findIndex(t => t.url === s.target.url);
      return j >= 0 ? {tab: free.splice(j, 1)[0]} : {};
    });
  }

  async function top(p = {}) {
    const seconds = p.seconds === undefined ? 3 : p.seconds;
    if (typeof seconds !== 'number' || !(seconds >= 1 && seconds <= 30)) throw new UserError('--seconds must be between 1 and 30');
    const sessions = await attachAll();
    try {
      const [tabs, a] = await Promise.all([listTabs(), sample(sessions)]);
      await sleep(seconds * 1000);
      const b = await sample(sessions);
      const dt = (b.at - a.at) / 1000;
      const owners = matchTabs(sessions, tabs);

      const procs = b.procs.map(q => {
        const before = a.procs.find(x => x.id === q.id);
        return {pid: q.id, type: q.type, cpu: before ? Math.max(0, (q.cpuTime - before.cpuTime) / dt) : null, pages: []};
      });
      sessions.forEach((s, i) => {
        const m0 = a.metrics[i], m1 = b.metrics[i];
        if (!m0 || !m1) return;
        const proc = procs.filter(q => q.type === 'renderer')
          .find(q => Math.abs(b.procs.find(x => x.id === q.pid).cpuTime - m1.ProcessTime) < MATCH_S);
        const o = owners[i];
        const page = {
          ...(o.tab ? {tab: o.tab.id, title: o.tab.title, url: stripUrl(o.tab.url), active: o.tab.active}
            : o.ui ? {ui: true, title: 'Vivaldi UI'} : {title: s.target.title, url: stripUrl(s.target.url)}),
          mainThread: Math.max(0, (m1.TaskDuration - m0.TaskDuration) / dt),
          jsHeap: m1.JSHeapUsedSize,
        };
        // The UI page is one renderer shown in several targets; keep it once.
        if (proc && !(page.ui && proc.pages.some(x => x.ui))) proc.pages.push(page);
      });
      const mem = await residentBytes(procs.map(q => q.pid));
      for (const q of procs) {
        q.memory = mem[q.pid] ?? null;
        q.pages.sort((x, y) => y.mainThread - x.mainThread);
        q.what = q.type === 'renderer' ? (q.pages.length ? null : 'renderer without a page (extension, worker, iframe of another site)')
          : KIND[q.type] || q.type;
      }
      procs.sort((x, y) => (y.cpu ?? 0) - (x.cpu ?? 0));
      return {seconds: Math.round(dt * 10) / 10, total: procs.reduce((s, q) => s + (q.cpu ?? 0), 0), processes: procs};
    } finally {
      for (const s of sessions) {
        cdp('Performance.disable', {}, s.sessionId).catch(() => {}).finally(() => cdp('Target.detachFromTarget', {sessionId: s.sessionId}).catch(() => {}));
      }
    }
  }

  return {top};
}
