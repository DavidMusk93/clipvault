/**
 * Live-update gate: an SSE / sync `update` must reach the model **in full** and on the
 * capture clock.
 *
 * Two product-loss modes this file executes, not just greps:
 *   1. A pull burst folded into one head merge. `wall_merge {"kind":"burst","n":3000}`
 *      was recorded on 2026-10-09 while `mergeHead` only ever pulls `PAGE_SIZE` (30)
 *      cards — ~2970 captured clips were in SQLite but absent from the wall until a
 *      reload. Draining by id must apply every id.
 *   2. A `kind=touch` re-copy bumps `clipboard_items.timestamp` (WallClockPolicy), so
 *      the row moves in the capture timeline. Reporting `'have'` on the stale position
 *      (and advancing `lastHeadSig`) left the card in its old day until a reload.
 *
 * Run via scripts/check-frontend.sh (listed in the gates comment).
 */
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { root } from './helpers/src.mjs';

const html = readFileSync(join(root, 'web/index.html'), 'utf8');
const check = readFileSync(join(root, 'scripts/check-frontend.sh'), 'utf8');

// jsdom is a dev-only dependency (`npm ci`). Load it once, defensively: the
// capture-clock assertions only read web/index.html and must keep running in a
// bare environment, and the day-scoped DOM test must degrade to a *reported*
// skip instead of an ERR_MODULE_NOT_FOUND that kills the whole file.
let JSDOM = null;
let skipJsdom = false;
try {
  ({ JSDOM } = await import('jsdom'));
} catch {
  skipJsdom = 'jsdom not installed — run `npm ci`';
}

/** Brace-matched `function name(...) { ... }` out of the inline app script (keeps `async`). */
function fnSource(name) {
  let start = html.indexOf(`function ${name}(`);
  assert.ok(start >= 0, `${name} not found in web/index.html`);
  if (html.slice(start - 6, start) === 'async ') start -= 6;
  const open = html.indexOf('{', start);
  let depth = 0;
  for (let i = open; i < html.length; i++) {
    if (html[i] === '{') depth += 1;
    else if (html[i] === '}') {
      depth -= 1;
      if (depth === 0) return html.slice(start, i + 1);
    }
  }
  throw new Error(`${name} has unbalanced braces`);
}

/** Read a numeric constant straight from index.html so a value change fails the gate. */
function constNumber(name) {
  const m = new RegExp(`const ${name} = (\\d+);`).exec(html);
  assert.ok(m, `missing const ${name} in web/index.html`);
  return Number(m[1]);
}

/**
 * Bind real index.html functions into one module scope with injected deps.
 * `deps` are destructured before `prologue`, `names` are the extracted functions,
 * `exports` is the object expression the module returns (state accessors included).
 */
function loadModule({ prologue = '', names, deps = {}, exports = '{}' }) {
  const keys = Object.keys(deps);
  const body = [
    keys.length ? `const { ${keys.join(', ')} } = deps;` : '',
    prologue,
    ...names.map(fnSource),
    `return (${exports});`,
  ].join('\n');
  return new Function('deps', body)(deps);
}

// ---------------------------------------------------------------------------
// 1. Burst drain: every id must be applied, bounded per pass, never a head merge.
// ---------------------------------------------------------------------------

function loadFlush() {
  const calls = { one: [], chunks: [], applied: [], resync: 0, timers: [] };
  const mod = loadModule({
    prologue: [
      'let pendingUpdateIds = new Set();',
      'let updateFlushTimer = 0;',
      `const UPDATE_IDS_MAX = ${constNumber('UPDATE_IDS_MAX')};`,
      `const UPDATE_CHUNK = ${constNumber('UPDATE_CHUNK')};`,
      `const UPDATE_FLUSH_MS = ${constNumber('UPDATE_FLUSH_MS')};`,
    ].join('\n'),
    names: ['wallFlushPlan', 'flushPendingUpdates', 'ingestClipIds', 'flushParkedUpdates'],
    deps: {
      window: { setTimeout: (fn, ms) => { calls.timers.push([fn, ms]); return 1; } },
      nm: () => {},
      ingestClipById: (id) => { calls.one.push(id); },
      scheduleResync: () => { calls.resync += 1; },
      fetchClipsByIds: async (ids) => { calls.chunks.push([...ids]); return ids.map((id) => ({ id })); },
      applyFreshItems: (items) => { calls.applied.push(items.length); return items.length; },
    },
    exports: `{
      wallFlushPlan, flushPendingUpdates, ingestClipIds, flushParkedUpdates,
      setIds(list) { pendingUpdateIds = new Set(list); },
      queued() { return [...pendingUpdateIds]; },
    }`,
  });
  return { mod, calls };
}

/** Let the module's voided async ingest settle (chunk fetches are awaited in order). */
function settle() {
  return new Promise((resolve) => setImmediate(resolve));
}

test('wall-live-update gate is registered in check-frontend.sh', () => {
  assert.match(check, /wall-live-update\.test\.mjs/);
});

test('a 3000-id pull burst is drained in full, by id, with no id dropped', async () => {
  const { mod, calls } = loadFlush();
  const ids = Array.from({ length: 3000 }, (_, i) => `ID-${i}`);
  const bound = constNumber('UPDATE_IDS_MAX');
  mod.setIds(ids);

  // Pass 1: one bounded pass goes out (chunked), the tail stays queued for the next tick.
  mod.flushPendingUpdates();
  await settle();
  assert.equal(mod.queued().length, 3000 - bound, 'the tail stays queued — it is not dropped');
  assert.equal(calls.timers.length, 1, 'the remainder drains on the next tick');
  assert.equal(calls.timers[0][1], constNumber('UPDATE_FLUSH_MS'));
  assert.equal(calls.resync, 0, 'a burst must never degrade into a 30-card head merge');
  assert.deepEqual(calls.one, [], 'a burst never becomes one fetch per item');
  assert.equal(calls.chunks.length, Math.ceil(bound / constNumber('UPDATE_CHUNK')), 'chunked fetch');
  assert.deepEqual(calls.chunks.flat(), ids.slice(0, bound), 'first pass in order, nothing dropped');
  assert.deepEqual(calls.applied, [bound], 'one repaint for the whole pass');

  // Pass 2: the drain completes.
  mod.flushPendingUpdates();
  await settle();
  assert.equal(mod.queued().length, 0, 'queue drained');
  assert.deepEqual(calls.chunks.flat(), ids, 'every id reached the ingest path exactly once');
});

test('one capture keeps the one-card path; parked flush shares one ingest truth', async () => {
  const { mod, calls } = loadFlush();
  assert.equal(mod.wallFlushPlan([], constNumber('UPDATE_IDS_MAX')), 'none');
  assert.equal(mod.wallFlushPlan(['a'], constNumber('UPDATE_IDS_MAX')), 'ids');

  mod.setIds(['single-1']);
  mod.flushPendingUpdates();
  assert.deepEqual(calls.one, ['single-1']);
  assert.deepEqual(calls.chunks, []);

  mod.setIds(['a', 'b', 'c']);
  await mod.flushParkedUpdates();
  assert.deepEqual(calls.chunks, [['a', 'b', 'c']], 'a wake batch is one bounded call');
  assert.equal(calls.applied.length, 1, 'and one repaint');
});

test('wiring: single-id path and parked flush call the shared helpers', () => {
  assert.match(
    fnSource('flushPendingUpdates'),
    /if \(pass\.length === 1\) \{ void ingestClipById\(pass\[0\]\); return; \}/,
  );
  assert.match(fnSource('flushParkedUpdates'), /await ingestClipIds\(ids\)/);
});

// ---------------------------------------------------------------------------
// 2. Capture clock: a re-copy moves the row, and the wall must follow it.
// ---------------------------------------------------------------------------

function loadApply() {
  const moves = [];
  const rebuilds = [];
  const prepends = [];
  const dayStats = [];
  const replaced = [];
  const mod = loadModule({
    prologue: [
      'let clips = [];',
      'let colHeights = null;',
      "let lastHeadSig = '';",
      `const PAGE_SIZE = ${constNumber('PAGE_SIZE')};`,
    ].join('\n'),
    names: ['sortClipsForFeed', 'dedupeClipsById', 'clipHeadSig', 'touchedRow', 'applyFreshItems'],
    deps: {
      itemIsPinned: (i) => !!(i && i.pinnedAt),
      rebuildFromData: (o) => { rebuilds.push(o || null); },
      replaceCardInPlace: (row) => { replaced.push(row); },
      prependCardsIncremental: (items) => { prepends.push([...items]); },
      clientFilter: (list) => list,
      moveTouchedCards: (items) => { moves.push([...items]); return items.length; },
      // Day headers are refetched from the store, never recounted from the model.
      scheduleDayStats: (reason) => { dayStats.push(reason); },
    },
    exports: `{
      sortClipsForFeed, dedupeClipsById, clipHeadSig, applyFreshItems,
      setClips(list) { clips = list; },
      getClips() { return clips; },
    }`,
  });
  return { mod, moves, rebuilds, prepends, dayStats, replaced };
}

test('a re-copy (newer capture timestamp) moves the row instead of being ignored', () => {
  const { mod, moves, dayStats } = loadApply();
  mod.setClips([
    { id: 'A', timestamp: 100, type: 'text', day: 'D-old' },
    { id: 'B', timestamp: 90, type: 'text', day: 'D-old' },
  ]);
  const applied = mod.applyFreshItems([{ id: 'A', timestamp: 200, type: 'text', day: 'D-new' }]);
  assert.equal(applied, 1, 'the move counts as applied work');
  assert.deepEqual(mod.getClips().map((c) => c.id), ['A', 'B'], 'A is now the newest row');
  assert.equal(mod.getClips()[0].timestamp, 200, 'the model carries the capture clock');
  assert.deepEqual(moves.map((m) => m.map((i) => i.id)), [['A']], 'the card follows in the feed');
  assert.deepEqual(dayStats, ['live'], 'the day header is re-aggregated from the store, not from the moved card');
});

test('an unchanged or older timestamp is a no-op (no churn, no repaint)', () => {
  const { mod, moves, rebuilds, prepends } = loadApply();
  mod.setClips([{ id: 'A', timestamp: 200, type: 'text', day: 'D0' }]);
  assert.equal(mod.applyFreshItems([{ id: 'A', timestamp: 200, type: 'text', day: 'D0' }]), 0);
  assert.equal(mod.applyFreshItems([{ id: 'A', timestamp: 150, type: 'text', day: 'D0' }]), 0);
  assert.deepEqual(moves, []);
  assert.deepEqual(rebuilds, []);
  assert.deepEqual(prepends, []);
});

test('the head signature carries the capture clock', () => {
  const { mod } = loadApply();
  const before = mod.clipHeadSig([{ id: 'A', timestamp: 100 }]);
  const after = mod.clipHeadSig([{ id: 'A', timestamp: 200 }]);
  assert.notEqual(before, after, 'a timestamp-only change must be visible to mergeHead');
  assert.equal(mod.clipHeadSig([{ id: 'A', timestamp: 100 }]), before, 'stable when unchanged');
});

// The metric that was missing on 2026-10-14: nothing measured "the model still disagrees
// with the server", so a wall that quietly stopped applying updates never turned red.
test('head drift is measured after the merge, so a real failure is visible', () => {
  const mod = loadModule({
    names: ['headDriftBreakdown', 'headDriftCount'],
    deps: {},
    exports: '{ headDriftBreakdown, headDriftCount }',
  });
  const server = [
    { id: 'A', timestamp: 200, pinnedAt: 5 },
    { id: 'B', timestamp: 100, pinnedAt: null },
  ];
  assert.equal(mod.headDriftCount(server, [
    { id: 'A', timestamp: 200, pinnedAt: 5 },
    { id: 'B', timestamp: 100, pinnedAt: null },
  ]), 0);
  // A kind=touch re-copy the model never followed.
  assert.equal(mod.headDriftCount(server, [{ id: 'A', timestamp: 100 }, { id: 'B', timestamp: 100 }]), 1);
  // A burst id that never landed.
  assert.equal(mod.headDriftCount(server, [{ id: 'B', timestamp: 100 }]), 1);
  // A pin the model missed.
  assert.equal(mod.headDriftCount(server, [{ id: 'A', timestamp: 200, pinnedAt: 9 }, { id: 'B', timestamp: 100 }]), 1);
  // mergeHead must report residual drift (budget 0) instead of applying silently.
  assert.match(fnSource('mergeHead'), /noteHeadDrift\(items, 'head'\)/);
  assert.match(fnSource('noteHeadDrift'), /nm\('wall_head_drift'/);
  assert.match(fnSource('noteHeadDrift'), /over: drift > 0/);
});

// ---------------------------------------------------------------------------
// 3. A move the tab never got an `update` for must still land on the resync.
//    Reproduced live 2026-10-15: freeze the page, re-copy a clip (kind=touch
//    bumps `timestamp`), come back → `visibilitychange` → `mergeHead` reported
//    `noop` and the card kept its old position forever (wall_head_drift 2-4).
// ---------------------------------------------------------------------------

function loadMergeHead(headItems, fullItems = {}) {
  const calls = { urls: [], merges: [], drift: [], moves: [], ghosts: [], rebuilds: 0 };
  const mod = loadModule({
    prologue: [
      'let clips = [];',
      "let lastHeadSig = '';",
      "const searchQuery = '';",
      "const currentView = 'all';",
      "const currentFilter = 'all';",
      `const PAGE_SIZE = ${constNumber('PAGE_SIZE')};`,
      `const GHOST_MAX = ${constNumber('GHOST_MAX')};`,
      "const API = '';",
    ].join('\n'),
    names: [
      'applyWallQueryParams', 'clipHeadSig', 'headDriftBreakdown', 'headDriftCount',
      'noteHeadDrift', 'pinFieldsFrom', 'sortClipsForFeed', 'dedupeClipsById',
      'touchedRow', 'applyFreshItems', 'fetchClipById', 'ghostCandidateIds', 'reapGhostCards', 'mergeHead',
    ],
    deps: {
      nm: (name, payload) => {
        if (name === 'wall_merge') calls.merges.push(payload);
        if (name === 'wall_head_drift') calls.drift.push(payload);
      },
      liveGet: async (url) => {
        calls.urls.push(url);
        const items = /ids=|id=/.test(url)
          ? Object.values(fullItems)
          : headItems;
        return {
          ok: true,
          headers: { get: () => null },
          json: async () => ({ items }),
        };
      },
      itemIsPinned: (i) => !!(i && i.pinnedAt),
      patchCardLinkState: () => {},
      notePinPlacement: () => 0,
      rebuildFromData: () => { calls.rebuilds += 1; },
      replaceCardInPlace: () => {},
      prependCardsIncremental: () => {},
      clientFilter: (list) => list,
      moveTouchedCards: (items) => { calls.moves.push(items.map((i) => i.id)); return items.length; },
      scheduleDayStats: () => {},
      applyRemoteClipRemoval: (d) => { calls.ghosts.push(d.id); },
    },
    exports: `{
      mergeHead,
      setClips(list) { clips = list; },
      getClips() { return clips; },
      setSig(s) { lastHeadSig = s; },
    }`,
  });
  return { mod, calls };
}

const headRow = (id, timestamp, extra = {}) => ({
  id, timestamp, type: 'text', pinned: false, pinnedAt: null,
  archived: false, inTrash: false, linkCount: 0, ...extra,
});

test('mergeHead follows a kind=touch move the SSE update never delivered', async () => {
  const { mod, calls } = loadMergeHead([headRow('A', 200), headRow('B', 90)]);
  mod.setClips([
    { id: 'A', timestamp: 100, type: 'text' },
    { id: 'B', timestamp: 90, type: 'text' },
  ]);

  await mod.mergeHead();

  assert.deepEqual(mod.getClips().map((c) => c.id), ['A', 'B'], 'A moved to the top of the capture order');
  assert.equal(mod.getClips()[0].timestamp, 200, 'the model carries the bumped capture clock');
  assert.deepEqual(calls.moves, [['A']], 'the card follows, day-scoped, not a full rebuild');
  assert.deepEqual(calls.urls.filter((u) => /ids=|id=/.test(u)), [],
    'the head payload already carries the clock — a move needs no extra fetch');
  const end = calls.merges.find((m) => m.payload && m.payload.kind === 'head' && m.payload.phase === 'end');
  assert.ok(end, 'the merge reports its end state');
  assert.equal(end.payload.reason, 'move', 'the metric names the move instead of reporting noop');
  assert.equal(end.payload.moved, 1);
  const drift = calls.drift.at(-1).payload;
  assert.equal(drift.miss, 0, 'the post-merge drift check is honest: the model now agrees');
  assert.equal(drift.stale_ts, 0);
});

test('mergeHead still inserts unknown ids and never rewinds the capture clock', async () => {
  const { mod, calls } = loadMergeHead([
    headRow('C', 300),
    headRow('A', 100),
    headRow('B', 90),
  ], { C: { id: 'C', timestamp: 300, type: 'text' } });
  mod.setClips([
    { id: 'A', timestamp: 100, type: 'text' },
    { id: 'B', timestamp: 90, type: 'text' },
  ]);

  await mod.mergeHead();

  assert.deepEqual(mod.getClips().map((c) => c.id), ['C', 'A', 'B'], 'the new row is inserted, A stays put');
  assert.deepEqual(calls.moves, [], 'only a *newer* clock moves a card');
  const end = calls.merges.find((m) => m.payload && m.payload.kind === 'head' && m.payload.phase === 'end');
  assert.equal(end.payload.reason, 'insert');
  assert.equal(calls.drift.at(-1).payload.miss, 0);
  assert.equal(calls.drift.at(-1).payload.stale_ts, 0);

  // A server clock *older* than the model is a disagreement we deliberately refuse to
  // follow — rewriting the capture order backwards is the 拨钟 failure, not a fix.
  const back = loadMergeHead([headRow('A', 50)]);
  back.mod.setClips([{ id: 'A', timestamp: 100, type: 'text' }]);
  await back.mod.mergeHead();
  assert.equal(back.mod.getClips()[0].timestamp, 100, 'the model keeps the newer capture clock');
  assert.deepEqual(back.calls.moves, []);
  const backDrift = back.calls.drift.at(-1).payload;
  assert.equal(backDrift.stale_ts, 1, 'and the disagreement is still reported, not hidden');
  assert.equal(backDrift.id0, 'A', 'the metric names the row so the failure can be looked up');
});

// ---------------------------------------------------------------------------
// 4. A delete missed while the socket was blind left a phantom card on the wall.
//    Reproduced live 2026-10-15: tear the EventSource down, DELETE a clip, resync —
//    the card stayed in the model at its old index. `?ids=` decides, never a guess.
// ---------------------------------------------------------------------------

test('ghost candidates are only rows the head can disprove', () => {
  const mod = loadModule({
    prologue: `const GHOST_MAX = ${constNumber('GHOST_MAX')};`,
    names: ['ghostCandidateIds'],
    deps: { itemIsPinned: (i) => !!(i && i.pinnedAt) },
    exports: '{ ghostCandidateIds }',
  });
  const head = [
    { id: 'h1', timestamp: 500, type: 'text' },
    { id: 'h2', timestamp: 400, type: 'text' },
    { id: 'h3', timestamp: 300, type: 'text' },
  ];
  const model = [
    { id: 'h1', timestamp: 500, type: 'text' },
    { id: 'deleted', timestamp: 450, type: 'text' },
    { id: 'h2', timestamp: 400, type: 'text' },
    { id: 'older-not-asked', timestamp: 200, type: 'text' },
    { id: 'note', timestamp: 480, type: 'note' },
    { id: 'pinned', timestamp: 10, type: 'text', pinnedAt: 9 },
  ];
  assert.deepEqual(mod.ghostCandidateIds(head, model), ['deleted', 'pinned'],
    'never ask the server about rows older than the head, notes, or rows already listed');
  assert.deepEqual(mod.ghostCandidateIds([], model), [], 'no head → no question');
});

function loadReaper({ batch, one }) {
  const removed = [];
  const metrics = [];
  let live = batch;
  const mod = loadModule({
    prologue: "const API = '';",
    names: ['confirmClipGone', 'reapGhostCards'],
    deps: {
      fetchClipsByIds: async () => {
        if (typeof live === 'function') return live();
        return live;
      },
      liveGet: one,
      applyRemoteClipRemoval: (d) => removed.push(d.id),
      nm: (name, extra) => metrics.push([name, extra && extra.payload]),
    },
    exports: '{ reapGhostCards }',
  });
  return { mod, removed, metrics };
}

const okBody = (items) => async () => ({ ok: true, json: async () => ({ items }) });

test('reapGhostCards removes only what the server disowns', async () => {
  const { mod, removed, metrics } = loadReaper({
    batch: [{ id: 'alive', timestamp: 450, type: 'text' }],
    one: okBody([]),
  });
  assert.equal(await mod.reapGhostCards(['alive', 'gone']), 1, 'one phantom');
  assert.deepEqual(removed, ['gone'], 'only the disowned row is dropped');
  assert.deepEqual(metrics, [['wall_merge', { kind: 'ghost', phase: 'end', n: 1 }]]);
  assert.equal(await mod.reapGhostCards([]), 0, 'nothing to ask is not a request');
});

test('a trashed or empty answer is a removal; an unanswered one is not', async () => {
  const trashed = loadReaper({
    batch: [{ id: 'alive', timestamp: 450, type: 'text' }, { id: 'gone', timestamp: 460, type: 'text', inTrash: true }],
    one: okBody([{ id: 'gone', inTrash: true }]),
  });
  assert.equal(await trashed.mod.reapGhostCards(['alive', 'gone']), 1, 'inTrash is a removal');
  assert.deepEqual(trashed.removed, ['gone']);

  // Never remove on a failure: a transient read error is "unknown", not "deleted".
  for (const one of [
    async () => ({ ok: false, json: async () => ({}) }),
    async () => { throw new Error('offline'); },
  ]) {
    const r = loadReaper({ batch: () => { throw new Error('offline'); }, one });
    assert.equal(await r.mod.reapGhostCards(['a']), 0, 'an unanswered question removes nothing');
    assert.deepEqual(r.removed, [], 'the card stays on the wall');
  }

  // The batch lookup alone never decides: a suspect is confirmed one by one.
  const revived = loadReaper({
    batch: () => { throw new Error('batch offline'); },
    one: okBody([{ id: 'a', inTrash: false }]),
  });
  assert.equal(await revived.mod.reapGhostCards(['a']), 0, 'a confirmed live row is kept');
  assert.deepEqual(revived.removed, []);
});

test('mergeHead asks on both exits, and never in search or trash views', () => {
  const src = fnSource('mergeHead');
  const calls = src.match(/await reapGhostCards\(ghosts\)/g) || [];
  assert.equal(calls.length, 2, 'the noop exit and the insert/move exit both converge');
  assert.match(fnSource('mergeHead'),
    /const ghosts = \(searchQuery \|\| currentView === 'trash'\) \? \[\] : ghostCandidateIds\(items, clips\)/,
    'a filtered view must not reap: the head is not the model there');
});

test('the drift metric names what disagrees, not just how many', () => {
  const mod = loadModule({
    names: ['headDriftBreakdown', 'headDriftCount', 'noteHeadDrift'],
    deps: { nm: () => {}, clips: [] },
    exports: '{ headDriftBreakdown, headDriftCount }',
  });
  const b = mod.headDriftBreakdown([
    { id: 'gone', timestamp: 1 },
    { id: 'moved', timestamp: 200 },
    { id: 'pinned', timestamp: 5, pinnedAt: 9 },
  ], [{ id: 'moved', timestamp: 100 }, { id: 'pinned', timestamp: 5, pinnedAt: 1 }]);
  assert.deepEqual(b.missing, ['gone']);
  assert.deepEqual(b.staleTs, ['moved']);
  assert.deepEqual(b.stalePin, ['pinned']);
  assert.equal(mod.headDriftCount([], []), 0);
});

test('a moved card leaves its old day, updates both headers, repacks only those days', { skip: skipJsdom }, async () => {
  const dom = new JSDOM(
    '<div id="grid">'
    + '<section class="day-group" data-day="2026/10/01">'
    + '<header class="day-head"></header>'
    + '<div class="masonry day-masonry"></div>'
    + '</section>'
    + '</div>',
  );
  const { document } = dom.window;
  const feed = document.getElementById('grid');
  const oldHost = feed.querySelector('.day-masonry');
  const card = document.createElement('div');
  card.className = 'm3-card';
  card.dataset.id = 'A';
  oldHost.appendChild(card);

  const refreshed = [];
  const packed = [];
  const mod = loadModule({
    prologue: [
      'let colHeights = 12;',
      `let clips = [{ id: 'A', type: 'text', day: '2026/10/14' }];`,
    ].join('\n'),
    names: ['moveTouchedCards'],
    deps: {
      clientFilter: (list) => list,
      rebuildFromData: () => { throw new Error('a day-scoped move must not rebuild the whole wall'); },
      wallFeedEl: () => feed,
      DayGroups: {
        keyForItem: () => '2026/10/14',
        group: () => [{ day: '2026/10/14' }],
      },
      renderDayRail: () => false,
      wallRestItems: () => [{ id: 'A', type: 'text', day: '2026/10/14' }],
      captureWallAnchor: () => null,
      cardCache: new Map([['A', card]]),
      ensureDaySection: (f, day) => {
        let sec = null;
        for (const el of f.children) {
          if (el.classList && el.classList.contains('day-group') && el.dataset.day === day) sec = el;
        }
        if (!sec) {
          sec = document.createElement('section');
          sec.className = 'day-group';
          sec.dataset.day = day;
          sec.innerHTML = '<header class="day-head"></header><div class="masonry day-masonry"></div>';
          f.appendChild(sec);
        }
        return sec;
      },
      dayHostOf: (sec) => (sec ? sec.querySelector('.day-masonry') : null),
      daySectionEl: (f, day) => {
        for (const el of f.children) {
          if (el.classList && el.classList.contains('day-group') && el.dataset.day === day) return el;
        }
        return null;
      },
      refreshDayHeadsFor: (days) => { refreshed.push([...days].sort()); },
      layoutMasonry: (host) => { packed.push(host.closest('.day-group').dataset.day); },
      restoreWallAnchor: () => {},
      observeDaySections: () => {},
      window: { scrollY: 0 },
      document: dom.window.document,
    },
    exports: '{ moveTouchedCards }',
  });

  const moved = mod.moveTouchedCards([{ id: 'A', type: 'text', day: '2026/10/14' }]);
  assert.equal(moved, 1);
  let newSec = null;
  for (const el of feed.children) {
    if (el.dataset.day === '2026/10/14') newSec = el;
  }
  assert.ok(newSec, 'the moved card opens its own capture day');
  assert.equal(newSec.querySelector('.m3-card').dataset.id, 'A', 'same card identity moved');
  assert.equal(oldHost.querySelector('.m3-card'), null, 'the card left its old day');
  assert.deepEqual(refreshed, [['2026/10/01', '2026/10/14']], 'both day headers keep honest counts');
  assert.deepEqual(packed.slice().sort(), ['2026/10/01', '2026/10/14'], 'only the affected days repack');
});

// ---------------------------------------------------------------------------
// 5. A pinned card must never leave the pin rail on a capture-clock move.
//    Reproduced live 2026-10-21: `96B04EE5` pinned 10/20, copied from its card on
//    10/21 (`capture_bump`, kind=touch) -> `wall_merge reason=move moved=1` ->
//    `moveTouchedCards` inserted the rail card into today's day section. The rail
//    showed one pin instead of two; `wall_head_drift` read 0 (the model was right).
// ---------------------------------------------------------------------------

test('a re-copied pinned row is refreshed in the rail, never moved into a day', () => {
  const { mod, moves, rebuilds, replaced } = loadApply();
  mod.setClips([
    { id: 'P', timestamp: 100, type: 'image', pinned: true, pinnedAt: 50, timeLocal: '2026/10/20 17:07:44' },
    { id: 'A', timestamp: 90, type: 'text' },
  ]);
  const applied = mod.applyFreshItems([{ id: 'P', timestamp: 200, type: 'image', pinned: true, pinnedAt: 50 }]);
  assert.equal(applied, 1);
  assert.deepEqual(moves, [], 'a pinned row is not a day move');
  assert.deepEqual(rebuilds, [], 'and needs no full rebuild');
  assert.deepEqual(replaced.map((r) => r.id), ['P'], 'the rail card re-renders with the bumped clock');
  const p = mod.getClips().find((c) => c.id === 'P');
  assert.equal(p.timestamp, 200);
  assert.equal(p.timeLocal, undefined, 'a head row drops the stale wall string instead of keeping the old day');
});

test('a mixed move hands only the unpinned rows to the day move', () => {
  const { mod, moves } = loadApply();
  mod.setClips([
    { id: 'P', timestamp: 100, type: 'image', pinnedAt: 50 },
    { id: 'A', timestamp: 90, type: 'text', timeLocal: '2026/10/20 10:00:00' },
  ]);
  mod.applyFreshItems([
    { id: 'P', timestamp: 300, type: 'image', pinnedAt: 50 },
    { id: 'A', timestamp: 200, type: 'text', timeLocal: '2026/10/21 15:00:00' },
  ]);
  assert.deepEqual(moves.map((m) => m.map((i) => i.id)), [['A']]);
  assert.equal(moves[0][0].timeLocal, '2026/10/21 15:00:00', 'a full row carries its new wall string');
});

test('a pin flip riding a move in one head merge re-places the cards', async () => {
  const { mod, calls } = loadMergeHead([
    headRow('A', 200),
    headRow('B', 90, { pinned: true, pinnedAt: 77 }),
  ]);
  mod.setClips([
    { id: 'A', timestamp: 100, type: 'text' },
    { id: 'B', timestamp: 90, type: 'text' },
  ]);
  await mod.mergeHead();
  assert.ok(calls.rebuilds >= 1, 'the incremental move path cannot carry B into the rail; rebuild');
  assert.deepEqual(mod.getClips().map((c) => c.id), ['B', 'A'], 'the new pin sorts to the head');
});

test('moveTouchedCards leaves a pinned rail card where it is', { skip: skipJsdom }, () => {
  const dom = new JSDOM(
    '<div id="gridPinned"></div><div id="grid">'
    + '<section class="day-group" data-day="2026/10/20"><div class="masonry day-masonry"></div></section>'
    + '</div>',
  );
  const { document } = dom.window;
  const rail = document.getElementById('gridPinned');
  const feed = document.getElementById('grid');
  const card = document.createElement('div');
  card.className = 'm3-card';
  card.dataset.id = 'P';
  rail.appendChild(card);
  const pinned = { id: 'P', type: 'image', pinnedAt: 5 };
  const mod = loadModule({
    prologue: `let colHeights = 1; let clips = [${JSON.stringify(pinned)}];`,
    names: ['moveTouchedCards'],
    deps: {
      clientFilter: (list) => list,
      rebuildFromData: () => { throw new Error('no rebuild for a rail-only move'); },
      wallFeedEl: () => feed,
      wallRestItems: () => [],
      DayGroups: { keyForItem: () => '2026/10/21', group: () => [] },
      renderDayRail: () => false,
      captureWallAnchor: () => null,
      cardCache: new Map([['P', card]]),
      ensureDaySection: () => { throw new Error('a pinned card must not open a day section'); },
      dayHostOf: () => null,
      daySectionEl: () => null,
      refreshDayHeadsFor: () => {},
      layoutMasonry: () => {},
      restoreWallAnchor: () => {},
      observeDaySections: () => {},
      window: { scrollY: 0 },
      document,
    },
    exports: '{ moveTouchedCards }',
  });
  assert.equal(mod.moveTouchedCards([{ ...pinned, timestamp: 999 }]), 0);
  assert.equal(card.parentNode, rail, 'the card stays in the pin rail');
});

test('pin placement is measured on the DOM, both directions', { skip: skipJsdom }, () => {
  const dom = new JSDOM('<div id="gridPinned"></div><div id="grid"></div>');
  const { document } = dom.window;
  const rail = document.getElementById('gridPinned');
  const feed = document.getElementById('grid');
  const mk = (id, host) => { const el = document.createElement('div'); el.dataset.id = id; host.appendChild(el); return el; };
  const cache = new Map([
    ['ok-pin', mk('ok-pin', rail)],
    ['lost-pin', mk('lost-pin', feed)],
    ['ok-rest', mk('ok-rest', feed)],
    ['stray', mk('stray', rail)],
  ]);
  const mod = loadModule({
    names: ['pinPlacementBreakdown'],
    deps: { itemIsPinned: (i) => !!(i && i.pinnedAt) },
    exports: '{ pinPlacementBreakdown }',
  });
  const b = mod.pinPlacementBreakdown([
    { id: 'ok-pin', pinnedAt: 1 }, { id: 'lost-pin', pinnedAt: 2 },
    { id: 'ok-rest' }, { id: 'stray' }, { id: 'unpainted', pinnedAt: 3 },
  ], rail, cache);
  assert.deepEqual(b.rail, ['lost-pin'], 'a pinned card painted into the feed');
  assert.deepEqual(b.feed, ['stray'], 'an unpinned card left in the rail');
  assert.deepEqual(b.missing, ['unpainted'], 'a model row with no card is absent, not "fine"');
  assert.match(fnSource('notePinPlacement'), /nm\('wall_pin_misplaced'/);
  assert.match(fnSource('mergeHead'), /notePinPlacement\('head'\)/);
  assert.match(html, /wall_pin_misplaced: \{ label: '[^']+', unit: 'count', budget: 0 \}/);
});

test('a model row with no card in the DOM is reported and healed, never skipped', () => {
  // The wall can hold a correct model (wall_head_drift 0) and still show nothing new:
  // the placement sweep skipped absent cards, so "the wall stopped updating" had no
  // metric and no heal. Presence is now its own count, with a cooldown so a row that
  // cannot be painted does not rebuild in a loop.
  const placement = fnSource('notePinPlacement');
  assert.match(placement, /if \(!n\) return noteCardPresence\(b, source\)/);
  const presence = fnSource('noteCardPresence');
  assert.match(presence, /nm\('wall_card_missing'/);
  assert.match(presence, /MISSING_HEAL_COOLDOWN_MS/);
  assert.match(presence, /rebuildFromData\(\{ preserveScroll: true \}\)/);
  assert.match(presence, /wallBootInflight/);
  assert.match(html, /wall_card_missing: \{ label: '[^']+', unit: 'count', budget: 0 \}/);
});

test('mergeHead coalesces SSE bursts into one round trip', () => {
  // On the public tunnel a wall pass is a full ~0.5s round trip. An SSE burst used to
  // fire mergeHead once per message, so N messages = N head fetches. `_inflight` +
  // `_again` keep it single-flight and re-run exactly once afterwards.
  const src = fnSource('mergeHead');
  assert.match(src, /if \(mergeHead\._inflight\) \{/, 'a second call must not start a second fetch');
  assert.match(src, /mergeHead\._again = true/, 'the message arriving mid-flight must not be dropped');
  assert.match(src, /mergeHead\._again = false;/, 'the coalesced pass must be consumed');
  assert.match(src, /await reapGhostCards\(ghosts\)/g);
});

test('feed thumbs use the grid tier and survive a transient failure', () => {
  // 640px-short-edge JPEGs cost 150-250KB on a hop that moves ~500KB/s while the wall
  // clamps the card to <=267x200 CSS. `grid` (480px) is the same pixels for ~55% of the
  // bytes. And a single tunnel hiccup must not paint "图片无法加载" forever: the error
  // handler retries with a cache-busting `rt=` before giving up.
  const thumb = fnSource('thumbSrc');
  assert.match(thumb, /size=grid&cv=4/);
  const wire = fnSource('wireThumb');
  assert.doesNotMatch(wire, /once: true/, 'a once-only error handler cannot retry');
  assert.match(wire, /wrap\.dataset\.thumbRetry/);
  assert.match(wire, /next\.searchParams\.set\('rt'/);
  assert.match(wire, /if \(!wrap\.isConnected \|\| !img\.isConnected\) return;/, 'a repaint abort is not a failure');
  assert.match(fnSource('retryBrokenThumbs'), /thumbRetryAll/);
  assert.match(html, /addEventListener\('online', \(\) => setTimeout\(retryBrokenThumbs/);
  assert.match(fnSource('refreshBackupStatus'), /backupStatusLastLiteAt < 5000/);
});
