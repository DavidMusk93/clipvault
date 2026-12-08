// model-status.mjs — 笔记输入面的模型运行状态条（v5）
//
// 数据源：cv-lm GET /status（127.0.0.1:8788），它聚合
//   本地 98M（:8787 /health）、compose Qwen（:8790 /health）、
//   最近 /complete 的 p50/p90、以及当前路由环境变量。
//
// 设计约束：
//   - 零依赖、Shadow DOM 隔离样式、不抢编辑器焦点（pointer-events 只在自身）
//   - 页面不可见时停止轮询；失败退避（4s → 30s），不刷日志
//   - 只读状态，不做任何写操作

const CVLM = 'http://127.0.0.1:8788';
const POLL_MS = 4000;
const POLL_ERR_MS = 30000;

const host = document.createElement('div');
host.id = 'cv-model-status';
host.style.cssText =
  'position:fixed;right:14px;bottom:12px;z-index:2147483000;' +
  'font:12px/1.45 -apple-system,BlinkMacSystemFont,"SF Pro Text",sans-serif;';
const root = host.attachShadow({ mode: 'open' });

root.innerHTML = `
<style>
  :host { all: initial; }
  .pill {
    display:flex; align-items:center; gap:8px; cursor:default;
    padding:6px 10px; border-radius:999px;
    background:rgba(250,250,252,.82); backdrop-filter:saturate(180%) blur(18px);
    border:1px solid rgba(0,0,0,.08); box-shadow:0 2px 10px rgba(0,0,0,.08);
    color:#3c3c43; white-space:nowrap; user-select:none;
  }
  .dot { width:8px; height:8px; border-radius:50%; background:#34c759; flex:0 0 auto; }
  .dot.warn { background:#ff9f0a; }
  .dot.bad { background:#ff3b30; }
  .sep { color:#c7c7cc; }
  .muted { color:#8e8e93; }
  .panel {
    display:none; position:absolute; right:0; bottom:34px; width:320px;
    padding:12px 14px; border-radius:12px; background:rgba(250,250,252,.96);
    border:1px solid rgba(0,0,0,.1); box-shadow:0 8px 28px rgba(0,0,0,.14);
    color:#1d1d1f;
  }
  .panel.open { display:block; }
  .row { display:flex; justify-content:space-between; gap:12px; padding:2px 0; }
  .row span:first-child { color:#6e6e73; }
  .mono { font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:11px; }
  .head { font-weight:600; margin-bottom:6px; }
  hr { border:none; border-top:1px solid rgba(0,0,0,.07); margin:8px 0; }
</style>
<div class="pill" id="pill" title="点击展开模型状态">
  <span class="dot" id="dot"></span>
  <span id="line">模型状态…</span>
</div>
<div class="panel" id="panel"></div>
`;

const dot = root.getElementById('dot');
const line = root.getElementById('line');
const pill = root.getElementById('pill');
const panel = root.getElementById('panel');

let open = false;
let timer = null;
let fails = 0;

pill.addEventListener('click', () => {
  open = !open;
  panel.classList.toggle('open', open);
  if (open) renderPanel(lastStatus);
});

let lastStatus = null;

function shortVer(v) {
  if (!v) return '未加载';
  const m = String(v).match(/v\d+/);
  return m ? m[0] : String(v).slice(0, 18);
}

function esc(s) {
  return String(s ?? '').replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c]));
}

function render(status, err) {
  const q = status?.recent?.complete || {};
  const mlx = status?.engines?.local_mlx_8787?.up;
  const qwen = status?.engines?.qwen_8790?.up;
  if (err) {
    dot.className = 'dot bad';
    line.innerHTML = `cv-lm 不可达 <span class="sep">·</span> <span class="muted">${esc(err)}</span>`;
    return;
  }
  let cls = 'dot';
  const parts = [];
  parts.push(`ghost ${esc(shortVer(status?.version))}`);
  if (q.p50_ms != null) parts.push(`${q.p50_ms}ms`);
  parts.push(`<span class="${mlx ? '' : 'muted'}">mlx ${mlx ? '✓' : '✗'}</span>`);
  parts.push(`<span class="${qwen ? '' : 'muted'}">qwen ${qwen ? '✓' : '✗'}</span>`);
  line.innerHTML = parts.join(' <span class="sep">·</span> ');
  if (!mlx && !qwen) cls = 'dot bad';
  else if (status?.degraded || !mlx || !qwen) cls = 'dot warn';
  dot.className = cls;
  if (open) renderPanel(status);
}

function renderPanel(status) {
  if (!status) {
    panel.innerHTML = '<div class="muted">还没有状态</div>';
    return;
  }
  const q = status.recent?.complete || {};
  const e = status.engines || {};
  const r = status.routes || {};
  const eng = (name, x) =>
    `<div class="row"><span>${esc(name)}</span><span class="mono">${
      x?.up ? 'up ' + (x.latency_ms ?? 0) + 'ms' : '<span style="color:#ff3b30">down</span>'
    }</span></div>`;
  panel.innerHTML = `
    <div class="head">ClipVault 个人模型</div>
    <div class="row"><span>bundle</span><span class="mono">${esc(shortVer(status.version))}</span></div>
    <div class="row"><span>ghost p50 / p90</span><span class="mono">${
      q.p50_ms ?? '—'} / ${q.p90_ms ?? '—'} ms · n=${q.n ?? 0}</span></div>
    <hr>
    ${eng('98M (MLX :8787)', e.local_mlx_8787)}
    ${eng('Qwen3-1.7B (:8790)', e.qwen_8790)}
    <hr>
    <div class="row"><span>complete →</span><span class="mono">${esc(r.complete_backend || '内置三层')}</span></div>
    <div class="row"><span>compose →</span><span class="mono">${esc(r.compose_backend || '内置')}</span></div>
    <hr>
    <div class="muted" style="font-size:11px">${esc(status.bundle || '')}</div>
  `;
}

async function tick() {
  if (document.visibilityState === 'hidden') {
    schedule(POLL_MS);
    return;
  }
  try {
    const res = await fetch(CVLM + '/status', { cache: 'no-store' });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    lastStatus = await res.json();
    fails = 0;
    render(lastStatus, null);
    schedule(POLL_MS);
  } catch (e) {
    fails += 1;
    render(lastStatus, fails > 1 ? 'cv-lm serve (:8788)' : String(e.message || e));
    schedule(fails > 2 ? POLL_ERR_MS : POLL_MS);
  }
}

function schedule(ms) {
  clearTimeout(timer);
  timer = setTimeout(tick, ms);
}

document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible') schedule(200);
});

if (document.body) document.body.appendChild(host);
else document.addEventListener('DOMContentLoaded', () => document.body.appendChild(host));
tick();

export { tick };
