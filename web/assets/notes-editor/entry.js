import { EditorView, keymap, lineNumbers, highlightActiveLine, highlightActiveLineGutter, drawSelection, Decoration, ViewPlugin, WidgetType, showTooltip } from '@codemirror/view'
import { EditorState, EditorSelection, Prec, StateField, StateEffect } from '@codemirror/state'
import { defaultKeymap, history, historyKeymap, indentWithTab } from '@codemirror/commands'
import { markdown } from '@codemirror/lang-markdown'
import { HighlightStyle, syntaxHighlighting, bracketMatching, indentOnInput } from '@codemirror/language'
import { tags as t } from '@lezer/highlight'
import { marked } from 'marked'
import DOMPurify from 'dompurify'
import { compileMarkdownBlocks, mapSourceToPreviewScroll, mapPreviewToSourceLine } from '../../markdown-render.mjs'
import { mountNotesPreview } from '../../notes-preview.mjs'
import { extractCalcExpr, formatCheckpoint, hrStampBlock, inFence, isHrLine, isStampLine, tryEval } from '../../notes-calc.mjs'
import { wrapAtomicTokens, guardRanges } from '../notes-wrap.mjs'
import { findRanges } from '../../notes-find.mjs'
import { proseTarget, loadIgnored, ignoreWord } from '../../notes-spell.mjs'

/* ── personal-lm: 打字补全（ghost text）+ 个人风格初稿 ─────────────
   服务: cv-lm serve @ 127.0.0.1:8788（LaunchAgent com.davidmusk.clipvault-lm）
   语义: 防抖 260ms → POST /complete → 灰色 ghost 插入预览 → Tab 接受 */
const LM_URL = 'http://127.0.0.1:8788'
const setLmGhost = StateEffect.define()
const clearLmGhost = StateEffect.define()

class LmGhostWidget extends WidgetType {
  constructor(text) { super(); this.text = text }
  eq(o) { return o.text === this.text }
  toDOM() {
    const s = document.createElement('span')
    s.className = 'cm-lm-ghost'
    s.textContent = this.text
    return s
  }
  ignoreEvent() { return true }
}

const lmGhostField = StateField.define({
  create() { return { text: '', pos: 0 } },
  update(v, tr) {
    for (const e of tr.effects) {
      if (e.is(setLmGhost)) return { text: e.value.text, pos: e.value.pos }
      if (e.is(clearLmGhost)) return { text: '', pos: 0 }
    }
    if (tr.docChanged || tr.selection) return { text: '', pos: 0 }
    return v
  },
  provide: (f) => EditorView.decorations.from(f, (v) => {
    if (!v.text) return Decoration.none
    return Decoration.set([Decoration.widget({
      widget: new LmGhostWidget(v.text), side: 1,
    }).range(v.pos)])
  }),
})

function acceptLmGhost(v) {
  const g = v.state.field(lmGhostField, false)
  if (!g || !g.text) return false
  const pos = v.state.selection.main.head
  if (pos !== g.pos) return false
  v.dispatch({
    changes: { from: pos, insert: g.text },
    selection: { anchor: pos + g.text.length },
    userEvent: 'input.personal-lm.accept',
  })
  return true
}

/* 从 ghost 开头切下一个“词块”：拉丁词(含尾部空白)/CJK 2字/一串标点。
   返回 null 表示 ghost 已无可切 */
const LM_CHUNK_RE = /^(?:[A-Za-z][A-Za-z0-9_-]*\s*|[\p{Script=Han}]{2}|[\p{P}\p{S}]+|\s+)/u
function splitLmChunk(text) {
  const m = LM_CHUNK_RE.exec(text)
  if (!m || !m[0]) return null
  // 纯空白尾巴只留下一个空格，避免一口气吞到底
  let chunk = m[0]
  if (/^\s+$/.test(chunk)) chunk = ' '
  const rest = text.slice(chunk.length)
  return { chunk, rest }
}

/* ⌘→：渐进接受。每按一次吞一个词块，剩余部分继续作为 ghost（连续按直到全部接受） */
function acceptLmGhostWord(v) {
  const g = v.state.field(lmGhostField, false)
  if (!g || !g.text) return false
  const pos = v.state.selection.main.head
  if (pos !== g.pos) return false
  const part = splitLmChunk(g.text)
  if (!part) return acceptLmGhost(v) // 兜底：切不动就整段接受
  v.dispatch({
    changes: { from: pos, insert: part.chunk },
    selection: { anchor: pos + part.chunk.length },
    effects: part.rest ? setLmGhost.of({ text: part.rest, pos: pos + part.chunk.length })
                       : clearLmGhost.of({}),
    userEvent: 'input.personal-lm.accept',
  })
  return true
}

/* ── 输入纠错（词典层）：Apple 式反馈 —— 只给可疑词加虚线下划线 + 词上方浮层，
   建议文本永不进正文（不挤动排版）。单击浮层 / ⌘. 采纳；继续打字 / Esc / 点别处即消失。
   "哪个词值得问" 的判定在 notes-spell.mjs，后端只做词典近邻。 ── */
const setLmFix = StateEffect.define()
const clearLmFix = StateEffect.define()

const lmFixField = StateField.define({
  create() { return null },
  update(v, tr) {
    for (const e of tr.effects) {
      if (e.is(setLmFix)) return e.value
      if (e.is(clearLmFix)) return null
    }
    if (!v || !tr.docChanged) return v
    // 词原样还在就跟着编辑走（下划线不该因为你在别处打字就消失）
    const from = tr.changes.mapPos(v.from, -1)
    const to = tr.changes.mapPos(v.to, 1)
    if (to - from !== v.bad.length || tr.state.sliceDoc(from, to) !== v.bad) return null
    return { ...v, from, to, caret: tr.changes.mapPos(v.caret, 1) }
  },
  provide: (f) => [
    EditorView.decorations.from(f, (v) => {
      if (!v) return Decoration.none
      return Decoration.set([Decoration.mark({ class: 'cm-lm-fix-word' }).range(v.from, v.to)])
    }),
    showTooltip.compute([f], (state) => {
      const v = state.field(f, false)
      if (!v) return null
      const sel = state.selection.main
      // 只在光标还停在"刚敲完那个词"的位置时浮出来：写到别处不该被挡
      if (!sel.empty || sel.head !== v.caret) return null
      return {
        pos: v.to,
        above: true,
        arrow: true,
        fix: v,
        eq: (o) => !!o && o.fix && o.fix.from === v.from && o.fix.bad === v.bad && o.fix.good === v.good,
        create(view) {
          const dom = document.createElement('div')
          dom.className = 'cm-lm-fix-pop'
          dom.setAttribute('role', 'button')
          dom.setAttribute('aria-label', `改为 ${v.good}`)
          const good = document.createElement('span')
          good.className = 'cm-lm-fix-good'
          good.textContent = v.good
          const hint = document.createElement('span')
          hint.className = 'cm-lm-fix-hint'
          hint.textContent = '⌘. 采纳 · Esc 忽略'
          dom.append(good, hint)
          dom.addEventListener('mousedown', (e) => {
            e.preventDefault()
            e.stopPropagation()
            applyLmFix(view, view.state.field(lmFixField, false))
          })
          return { dom }
        },
      }
    }),
  ],
})

function applyLmFix(view, fix) {
  if (!fix) return false
  if (view.state.sliceDoc(fix.from, fix.to) !== fix.bad) return false
  view.dispatch({
    changes: { from: fix.from, to: fix.to, insert: fix.good },
    selection: { anchor: fix.from + fix.good.length },
    userEvent: 'input.personal-lm.fix',
  })
  return true
}

function acceptLmFix(v) { return applyLmFix(v, v.state.field(lmFixField, false)) }

/* 输入法组字 / 失焦：立刻收起（中文候选阶段弹英文提示是最糟的时机） */
const lmFixGuards = EditorView.domEventHandlers({
  compositionstart: (e, view) => {
    if (view.state.field(lmFixField, false)) view.dispatch({ effects: clearLmFix.of({}) })
    return false
  },
  blur: (e, view) => {
    if (view.state.field(lmFixField, false)) view.dispatch({ effects: clearLmFix.of({}) })
    return false
  },
})

const lmFixIgnored = loadIgnored()
let lmFixTimer = 0
let lmFixPending = ''   // 同一个词只打扰一次

function inlineCodeAt(state, pos) {
  const line = state.doc.lineAt(pos)
  return ((state.sliceDoc(line.from, pos).match(/`/g) || []).length) % 2 === 1
}

const lmFixer = EditorView.updateListener.of((u) => {
  if (!u.docChanged) return
  const view = u.view
  const tr = u.transactions[u.transactions.length - 1]
  if (tr && (tr.userEvent || '').startsWith('input.personal-lm')) return
  if (view.composing) return
  const cur = view.state.selection.main
  if (!cur.empty) return
  const line = view.state.doc.lineAt(cur.head)
  const target = proseTarget({
    before: view.state.sliceDoc(line.from, cur.head),
    after: view.state.sliceDoc(cur.head, line.to),
    inCode: inFence(prevLines(view.state, line.number)) || inlineCodeAt(view.state, cur.head),
    ignored: lmFixIgnored,
  })
  if (!target || target.word === lmFixPending) return
  const from = line.from + target.start
  const to = line.from + target.end
  const word = target.word
  const caret = cur.head
  clearTimeout(lmFixTimer)
  lmFixTimer = setTimeout(() => {
    if (view.state.sliceDoc(from, to) !== word) return
    lmFixPending = word
    fetch(LM_URL + '/correct', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ word }),
    })
      .then((r) => (r.ok ? r.json() : null))
      .then((d) => {
        const good = d && d.suggestion
        if (!good || good === word) return
        const now = view.state.selection.main
        // 词还在原位、光标仍停在词后的分隔符（用户没走开）才提示
        if (!now.empty || now.head !== caret || view.state.sliceDoc(from, to) !== word) return
        view.dispatch({ effects: setLmFix.of({ from, to, bad: word, good, caret: now.head }) })
      })
      .catch(() => {})
  }, 300)
})

function lmCompose(v) {
  const topic = window.prompt('个人风格初稿 · 主题 / 一句话需求')
  if (!topic || !topic.trim()) return true
  const pos = v.state.selection.main.head
  fetch(LM_URL + '/compose', {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ prompt: topic, max_tokens: 220 }),
  })
    .then((r) => (r.ok ? r.json() : null))
    .then((d) => {
      const text = d && d.text
      if (!text) { window.alert('cv-lm 未返回内容（检查 127.0.0.1:8788 /health）'); return }
      v.dispatch({ changes: { from: pos, insert: text + '\n\n' }, userEvent: 'input.personal-lm.compose' })
    })
    .catch(() => window.alert('cv-lm 不可达：先启动 cv-lm serve（port 8788）'))
  return true
}

let lmTimer = 0
  // 上下文窗口：Qwen 后端带 2000 字符（当前 note 全文谱系，让补全理解上下文）；
  // 98M 小模型时代只有 400 —— 切 Qwen 后这是发挥能力的关键
  const LM_CTX_CHARS = 2000
  const lmCompleter = EditorView.updateListener.of((u) => {
  // 词级接受事务自带新 ghost（剩余部分），不能清掉 —— 只跳过清除，不重拉请求
  if (u.transactions.some((t) => (t.userEvent || '').startsWith('input.personal-lm.accept'))) return
  if (!u.docChanged && !u.selectionSet) return
  const view = u.view
  view.dispatch({ effects: clearLmGhost.of({}) })
  if (!u.docChanged) return
  const cur = u.state.selection.main
  if (!cur.empty) return
  const prefix = u.state.doc.sliceString(Math.max(0, cur.head - LM_CTX_CHARS), cur.head)
  if (!prefix.trim()) return
  clearTimeout(lmTimer)
  lmTimer = setTimeout(() => {
    fetch(LM_URL + '/complete', {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ prefix, max_tokens: 16 }),
    })
      .then((r) => (r.ok ? r.json() : null))
      .then((d) => {
        const text = d && d.completion
        const now = view.state.selection.main
        if (!text || !now.empty) return
        const nowPrefix = view.state.doc.sliceString(Math.max(0, now.head - LM_CTX_CHARS), now.head)
        if (nowPrefix !== prefix) return // 光标已移动或文档已变
        // ghost 上限：宁短勿长，超过 120 字符的部分丢弃（词级 ⌘→ 可继续要回）
        const ghost = text.length > 120 ? text.slice(0, 120) : text
        view.dispatch({ effects: setLmGhost.of({ text: ghost, pos: now.head }) })
      })
      .catch(() => {}) // cv-lm 未起：静默降级，编辑器不受影响
  }, 150)
})

const MODE_KEY = 'clipvault.notes.mode'
const SPLIT_KEY = 'clipvault.notes.split'
const WRAP_KEY = 'clipvault.notes.codeWrap'
const FIND_CASE_KEY = 'clipvault.notes.find.case'
const FIND_WORD_KEY = 'clipvault.notes.find.word'
const MODES = ['source', 'split', 'preview']

function emptyFindSpec() {
  return { tokens: [], query: '', caseSensitive: false, wholeWord: false }
}

const setFindQuery = StateEffect.define()
const clearFindQuery = StateEffect.define()

/** Source-pane find: decorate every hit; the active one gets an accent underline. */
const findField = StateField.define({
  create() { return { spec: emptyFindSpec(), active: 0, ranges: [] } },
  update(value, tr) {
    for (const e of tr.effects) {
      if (e.is(clearFindQuery)) return { spec: emptyFindSpec(), active: 0, ranges: [] }
      if (e.is(setFindQuery)) {
        const spec = e.value.spec || emptyFindSpec()
        const ranges = findRanges(tr.state.doc.toString(), spec)
        const active = ranges.length ? Math.min(Math.max(0, e.value.active || 0), ranges.length - 1) : 0
        return { spec, active, ranges }
      }
    }
    if (!value.spec.tokens.length && !value.spec.query) return value
    if (tr.docChanged) {
      const ranges = findRanges(tr.state.doc.toString(), value.spec)
      const active = ranges.length ? Math.min(value.active, ranges.length - 1) : 0
      return { spec: value.spec, active, ranges }
    }
    return value
  },
  provide: (f) => EditorView.decorations.from(f, (v) => {
    if (!v.ranges.length) return Decoration.none
    return Decoration.set(v.ranges.map((r, i) => Decoration.mark({
      class: i === v.active ? 'cm-find-hit cm-find-active' : 'cm-find-hit',
    }).range(r.from, r.to)))
  }),
})

const atomicWrapMark = Decoration.mark({ class: 'cm-atomic' })

/**
 * Editor marks for token-atomic wrapping, visible ranges only: the list rebuilds
 * on every edit and scroll, so it must never walk the whole document.
 */
function atomicWrapDecorations(view) {
  const doc = view.state.doc
  const ranges = []
  for (const { from, to } of view.visibleRanges) {
    const first = doc.lineAt(from).number
    const last = doc.lineAt(to).number
    for (let n = first; n <= last; n++) {
      const line = doc.line(n)
      for (const r of guardRanges(line.text)) {
        ranges.push(atomicWrapMark.range(line.from + r.start, line.from + r.end))
      }
    }
  }
  return Decoration.set(ranges, true)
}

/** Source/split wrap is token-atomic too: UAX #14 breaks after `-`, so `--ip`
 * would split. Runs with an inner break point get a `.cm-atomic` mark; the CSS
 * makes the mark an inline-block, so the run moves as one unit. */
const atomicWrapField = ViewPlugin.fromClass(class {
  constructor(view) { this.decorations = atomicWrapDecorations(view) }
  update(u) { if (u.docChanged || u.viewportChanged) this.decorations = atomicWrapDecorations(u.view) }
}, { decorations: (v) => v.decorations })

function loadCodeWrap() {
  try { return localStorage.getItem(WRAP_KEY) === '1' } catch (_) { return false }
}

function loadFindOption(key) {
  try { return localStorage.getItem(key) === '1' } catch (_) { return false }
}

function copyNotesCode(text, btn) {
  const done = () => {
    if (!btn) return
    btn.textContent = '已复制'
    window.setTimeout(() => { btn.textContent = '复制' }, 1400)
  }
  const fallback = () => {
    const ta = document.createElement('textarea')
    ta.value = String(text || '')
    ta.setAttribute('readonly', '')
    ta.style.position = 'fixed'
    ta.style.left = '-9999px'
    document.body.appendChild(ta)
    ta.select()
    try { document.execCommand('copy'); done() } catch (_) {}
    document.body.removeChild(ta)
  }
  if (navigator.clipboard && navigator.clipboard.writeText) {
    navigator.clipboard.writeText(String(text || '')).then(done).catch(fallback)
  } else {
    fallback()
  }
}

const notesTheme = EditorView.theme({
  '&': {
    height: '100%',
    background: 'transparent',
    fontSize: '14.5px',
    color: '#1d1d1f',
  },
  '&.cm-focused': { outline: 'none' },
  '.cm-scroller': {
    fontFamily: '"JetBrains Mono", ui-monospace, "SF Mono", SFMono-Regular, Menlo, Consolas, monospace',
    lineHeight: '1.62',
    fontVariantLigatures: 'none',
    overflow: 'auto',
  },
  '.cm-content': {
    padding: '16px 20px 56px 8px',
    caretColor: '#1d1d1f',
  },
  '.cm-gutters': {
    background: 'transparent',
    border: 'none',
    color: 'rgba(60,60,67,0.28)',
  },
  '.cm-activeLine': { backgroundColor: 'rgba(0,0,0,0.035)' },
  '.cm-activeLineGutter': { backgroundColor: 'transparent' },
  '.cm-lineNumbers .cm-gutterElement': { minWidth: '2.2em', padding: '0 10px 0 6px' },
  '.cm-selectionBackground': { background: 'rgba(0, 113, 227, 0.16)' },
  '&.cm-focused .cm-selectionBackground': { background: 'rgba(0, 113, 227, 0.2)' },
  '.cm-cursor': { borderLeftColor: '#1d1d1f' },
  '.cm-calc-ghost': {
    color: '#86868b',
    fontStyle: 'italic',
    pointerEvents: 'none',
  },
  '.cm-find-hit': {
    backgroundColor: 'rgba(255, 214, 10, 0.55)',
    borderRadius: '3px',
  },
  '.cm-find-active': {
    backgroundColor: 'rgba(255, 214, 10, 0.7)',
    textDecoration: 'underline',
    textDecorationColor: '#0071e3',
    textDecorationThickness: '1.5px',
  },
})

/* Xcode Light — headings stay ink, code tokens stay quiet. */
const appleLight = HighlightStyle.define([
  { tag: t.heading, color: '#1d1d1f', fontWeight: '650' },
  { tag: t.strong, fontWeight: '650' },
  { tag: t.emphasis, fontStyle: 'italic' },
  { tag: t.strikethrough, textDecoration: 'line-through', color: '#86868b' },
  { tag: t.link, color: '#0071e3' },
  { tag: t.url, color: '#6e6e73' },
  { tag: t.comment, color: '#6e6e73', fontStyle: 'italic' },
  { tag: t.keyword, color: '#9b2393' },
  { tag: t.string, color: '#c41a16' },
  { tag: t.number, color: '#1c00cf' },
  { tag: t.bool, color: '#1c00cf' },
  { tag: t.typeName, color: '#0b84d2' },
  { tag: t.className, color: '#0b84d2' },
  { tag: t.atom, color: '#0b84d2' },
  { tag: t.meta, color: '#6e6e73' },
  { tag: t.processingInstruction, color: '#86868b' },
  { tag: t.punctuation, color: '#86868b' },
  { tag: t.operator, color: '#4a4a4a' },
  { tag: t.contentSeparator, color: '#d2d2d7' },
  { tag: t.monospace, color: '#1d1d1f' },
])

function loadMode() {
  return 'preview'
}

function loadSplit() {
  try {
    const n = Number(localStorage.getItem(SPLIT_KEY))
    if (Number.isFinite(n) && n > 0.22 && n < 0.78) return n
  } catch (_) {}
  return 0.46
}

function wrapSelection(view, left, right) {
  const r = right ?? left
  const sel = view.state.selection.main
  const text = view.state.sliceDoc(sel.from, sel.to)
  const aroundLeft = view.state.sliceDoc(Math.max(0, sel.from - left.length), sel.from)
  const aroundRight = view.state.sliceDoc(sel.to, Math.min(view.state.doc.length, sel.to + r.length))
  if (aroundLeft === left && aroundRight === r) {
    view.dispatch({
      changes: { from: sel.from - left.length, to: sel.to + r.length, insert: text },
      selection: { anchor: sel.from - left.length, head: sel.from - left.length + text.length },
    })
    view.focus()
    return true
  }
  if (text.startsWith(left) && text.endsWith(r) && text.length >= left.length + r.length) {
    const inner = text.slice(left.length, text.length - r.length)
    view.dispatch({
      changes: { from: sel.from, to: sel.to, insert: inner },
      selection: { anchor: sel.from, head: sel.from + inner.length },
    })
    view.focus()
    return true
  }
  const insert = left + text + r
  const innerFrom = sel.from + left.length
  view.dispatch({
    changes: { from: sel.from, to: sel.to, insert },
    selection: { anchor: innerFrom, head: innerFrom + text.length },
  })
  view.focus()
  return true
}

function prefixLines(view, prefix) {
  const sel = view.state.selection.main
  const fromLine = view.state.doc.lineAt(sel.from)
  const toLine = view.state.doc.lineAt(sel.to)
  const changes = []
  for (let n = fromLine.number; n <= toLine.number; n++) {
    const line = view.state.doc.line(n)
    if (line.text.startsWith(prefix)) continue
    changes.push({ from: line.from, insert: prefix })
  }
  if (changes.length) view.dispatch({ changes })
  view.focus()
}

/** Nested ordered: 1. / a. / i. (Google Docs). 4 spaces per level so GFM nests. */
const LIST_ITEM = /^(\s*)([-*+]|\d+[.)]|[a-z][.)]|[ivxlcdm]+[.)])(\s+)(.*)$/i

function toRoman(n) {
  const map = [[10, 'x'], [9, 'ix'], [5, 'v'], [4, 'iv'], [1, 'i']]
  let s = ''
  for (const [v, sym] of map) {
    while (n >= v) { s += sym; n -= v }
  }
  return s || 'i'
}

function fromRoman(raw) {
  const map = { i: 1, v: 5, x: 10, l: 50, c: 100 }
  let n = 0
  let prev = 0
  for (const ch of String(raw).toLowerCase().split('').reverse()) {
    const v = map[ch] || 0
    n += v < prev ? -v : v
    prev = v
  }
  return n
}

function olMarker(depth, index) {
  const d = ((depth % 3) + 3) % 3
  if (d === 0) return `${index + 1}.`
  if (d === 1) return `${String.fromCharCode(97 + (index % 26))}.`
  return `${toRoman(index + 1)}.`
}

function nextOlMarker(marker, indentCols) {
  const body = marker.replace(/[.)]$/, '')
  const depth = Math.floor((indentCols || 0) / 4)
  const d = ((depth % 3) + 3) % 3
  if (d === 1 || (/^[a-z]$/i.test(body) && d !== 2)) {
    const c = body.toLowerCase().charCodeAt(0) + 1
    return c > 122 ? 'a.' : `${String.fromCharCode(c)}.`
  }
  if (d === 2 || /^[ivxlcdm]+$/i.test(body)) return `${toRoman(fromRoman(body) + 1)}.`
  const n = Number(body)
  return `${(Number.isFinite(n) ? n : 0) + 1}.`
}

function listDepth(indent) {
  return Math.min(6, Math.floor(indent.replace(/\t/g, '    ').length / 4))
}

function lastSiblingOlMarker(doc, beforeLineNum, targetDepth) {
  for (let n = beforeLineNum; n >= 1; n--) {
    const text = doc.line(n).text
    if (!text.trim()) continue
    const p = LIST_ITEM.exec(text)
    if (!p) return null
    const d = listDepth(p[1])
    if (d > targetDepth) continue
    if (d < targetDepth) return null
    if (/^[-*+]$/.test(p[2])) return null
    return p[2]
  }
  return null
}

function indentList(view, dir) {
  const sel = view.state.selection.main
  const fromLine = view.state.doc.lineAt(sel.from)
  const toLine = view.state.doc.lineAt(sel.to)
  const rows = []
  for (let n = fromLine.number; n <= toLine.number; n++) {
    const line = view.state.doc.line(n)
    const m = LIST_ITEM.exec(line.text)
    if (m) rows.push({ line, m })
  }
  if (!rows.length) return false
  let olNext = null
  const changes = []
  for (const { line, m } of rows) {
    const depth = listDepth(m[1])
    const next = Math.max(0, Math.min(6, depth + dir))
    const rest = m[4]
    const isUl = /^[-*+]$/.test(m[2])
    const spaces = '    '.repeat(next)
    let marker
    if (isUl) {
      marker = m[2]
      olNext = null
    } else {
      if (olNext == null) {
        const prev = lastSiblingOlMarker(view.state.doc, fromLine.number - 1, next)
        olNext = prev ? nextOlMarker(prev, next * 4) : olMarker(next, 0)
      }
      marker = olNext
      olNext = nextOlMarker(marker, next * 4)
    }
    changes.push({
      from: line.from,
      to: line.to,
      insert: `${spaces}${marker} ${rest}`,
    })
  }
  view.dispatch({ changes, userEvent: dir > 0 ? 'indent' : 'dedent' })
  return true
}

function continueList(view) {
  const sel = view.state.selection.main
  if (!sel.empty) return false
  const head = sel.head
  const line = view.state.doc.lineAt(head)
  const m = LIST_ITEM.exec(line.text)
  if (!m) return false
  const markerEnd = line.from + m[1].length + m[2].length + m[3].length
  if (head < markerEnd) return false
  const after = view.state.sliceDoc(head, line.to)
  const indentCols = m[1].replace(/\t/g, '    ').length
  if (!m[4].trim() && !after.trim()) {
    const depth = Math.floor(indentCols / 4)
    if (depth > 0) return indentList(view, -1)
    view.dispatch({
      changes: { from: line.from, to: line.to, insert: '' },
      userEvent: 'delete.list',
    })
    return true
  }
  const isUl = /^[-*+]$/.test(m[2])
  const marker = isUl ? m[2] : nextOlMarker(m[2], indentCols)
  const insert = `\n${m[1]}${marker} ${after}`
  const caret = head + 1 + m[1].length + marker.length + 1
  view.dispatch({
    changes: { from: head, to: line.to, insert },
    selection: { anchor: caret },
    userEvent: 'input',
  })
  return true
}

function prevLines(state, lineNum) {
  const out = []
  for (let n = 1; n < lineNum; n++) out.push(state.doc.line(n).text)
  return out
}

const setCalc = StateEffect.define()
const clearCalc = StateEffect.define()

class CalcGhost extends WidgetType {
  constructor(text) {
    super()
    this.text = text
  }
  eq(other) { return other instanceof CalcGhost && other.text === this.text }
  toDOM() {
    const el = document.createElement('span')
    el.className = 'cm-calc-ghost'
    el.textContent = this.text
    return el
  }
  ignoreEvent() { return true }
}

const calcField = StateField.define({
  create() { return null },
  update(value, tr) {
    for (const e of tr.effects) {
      if (e.is(setCalc)) return e.value
      if (e.is(clearCalc)) return null
    }
    if (!value) return null
    if (tr.docChanged) return null
    const sel = tr.selection || tr.state.selection
    if (!sel.main.empty || sel.main.head !== value.pos) return null
    return value
  },
  provide: (f) => EditorView.decorations.from(f, (v) => {
    if (!v) return Decoration.none
    return Decoration.set([
      Decoration.widget({ widget: new CalcGhost('\u00a0' + v.result), side: 1 }).range(v.pos),
    ])
  }),
})

function acceptCalc(view) {
  const v = view.state.field(calcField, false)
  if (!v) return false
  const insert = ' ' + v.result
  view.dispatch({
    changes: { from: v.pos, insert },
    selection: { anchor: v.pos + insert.length },
    effects: clearCalc.of(null),
    userEvent: 'input.calc',
  })
  return true
}

function dismissCalc(view) {
  const fix = view.state.field(lmFixField, false)
  if (fix) {
    // Esc = "这个词别管了"：记进忽略表，别在同一个词上反复打扰
    ignoreWord(fix.bad)
    view.dispatch({ effects: clearLmFix.of({}) })
    return true
  }
  if (!view.state.field(calcField, false)) return false
  view.dispatch({ effects: clearCalc.of(null) })
  return true
}

function stampHrCheckpoint(view) {
  const sel = view.state.selection.main
  if (!sel.empty) return false
  const line = view.state.doc.lineAt(sel.head)
  if (!isHrLine(line.text)) return false
  if (inFence(prevLines(view.state, line.number))) return false
  if (line.number < view.state.doc.lines && isStampLine(view.state.doc.line(line.number + 1).text)) {
    return false
  }
  const stamp = formatCheckpoint()
  const insert = `\n${stamp}\n\n`
  view.dispatch({
    changes: { from: line.to, insert },
    selection: { anchor: line.to + insert.length },
    userEvent: 'input.checkpoint',
  })
  return true
}

function notesInput(view, from, to, text) {
  if (from !== to) return false
  if (text !== '-' && text !== '=' && text !== '＝') return false
  const sel = view.state.selection.main
  if (!sel.empty || sel.head !== from) return false
  const line = view.state.doc.lineAt(from)
  const fenced = inFence(prevLines(view.state, line.number))

  if (text === '-') {
    if (fenced) return false
    const nextLine = line.text.slice(0, from - line.from) + '-' + line.text.slice(to - line.from)
    if (!isHrLine(nextLine)) return false
    if (line.number < view.state.doc.lines && isStampLine(view.state.doc.line(line.number + 1).text)) {
      return false
    }
    const stamp = formatCheckpoint()
    const insert = `-\n${stamp}\n\n`
    view.dispatch({
      changes: { from, to, insert },
      selection: { anchor: from + insert.length },
      userEvent: 'input.checkpoint',
    })
    return true
  }

  if (fenced) return false
  const lineAfter = line.text.slice(0, from - line.from) + '=' + line.text.slice(to - line.from)
  const expr = extractCalcExpr(lineAfter, from - line.from + 1)
  const result = expr ? tryEval(expr) : null
  if (!result) return false
  view.dispatch({
    changes: { from, to, insert: '=' },
    selection: { anchor: from + 1 },
    effects: setCalc.of({ pos: from + 1, result }),
    userEvent: 'input',
  })
  return true
}

function insertBlock(view, text) {
  const sel = view.state.selection.main
  const line = view.state.doc.lineAt(sel.from)
  const needsNl = line.from !== sel.from && !line.text.endsWith('\n')
  view.dispatch(view.state.replaceSelection((needsNl ? '\n' : '') + text))
  view.focus()
}

async function mount(root, opts) {
  opts = opts || {}
  const upload = typeof opts.uploadImage === 'function' ? opts.uploadImage : null
  const onUpdate = typeof opts.onUpdate === 'function' ? opts.onUpdate : null
  const onMetric = typeof opts.onMetric === 'function' ? opts.onMetric : null
  const t0 = performance.now()

  root.replaceChildren()
  root.classList.add('notes-work')

  const sourceEl = document.createElement('div')
  sourceEl.className = 'notes-source'
  sourceEl.id = 'notesSource'
  const splitEl = document.createElement('div')
  splitEl.className = 'notes-splitter'
  splitEl.tabIndex = 0
  splitEl.setAttribute('role', 'separator')
  splitEl.setAttribute('aria-orientation', 'vertical')
  const previewEl = document.createElement('div')
  previewEl.className = 'notes-preview'
  previewEl.id = 'notesPreview'
  const previewInner = document.createElement('div')
  previewInner.className = 'notes-preview-inner'
  previewEl.appendChild(previewInner)
  root.append(sourceEl, splitEl, previewEl)
  const preview = mountNotesPreview(previewInner)

  function syncCodeWrap() {
    const on = loadCodeWrap()
    previewInner.querySelectorAll('.notes-code').forEach((el) => {
      el.classList.toggle('is-wrap', on)
      const b = el.querySelector('.notes-code-wrap')
      if (!b) return
      b.classList.toggle('is-on', on)
      b.setAttribute('aria-pressed', on ? 'true' : 'false')
    })
  }

  previewEl.addEventListener('click', (e) => {
    const t = e.target
    const wrapBtn = t && t.closest && t.closest('.notes-code-wrap')
    if (wrapBtn && previewEl.contains(wrapBtn)) {
      e.preventDefault()
      e.stopPropagation()
      try { localStorage.setItem(WRAP_KEY, loadCodeWrap() ? '0' : '1') } catch (_) {}
      syncCodeWrap()
      return
    }
    const btn = t && t.closest && t.closest('.notes-code-copy')
    if (!btn || !previewEl.contains(btn)) return
    e.preventDefault()
    e.stopPropagation()
    const box = btn.closest('.notes-code')
    const pre = box && box.querySelector('pre')
    copyNotesCode(pre ? pre.textContent : '', btn)
  })

  let applying = false
  let gen = 0
  let lastMd = String(opts.markdown || '')
  let lastHash = ''
  let previewRaf = 0
  let mode = (opts.mode && MODES.includes(opts.mode)) ? opts.mode : loadMode()
  let split = loadSplit()
  let syncing = false
  let paintingPreview = false
  let firstPaintDone = false
  let findSpec = emptyFindSpec()
  let findBarVisible = false
  let findBarHeight = 0
  let findOrigin = ''
  let findActive = 0
  let findChangeCb = null
  let findCase = loadFindOption(FIND_CASE_KEY)
  let findWord = loadFindOption(FIND_WORD_KEY)
  let previewRanges = []
  let previewPainted = false
  let findWantScroll = false

  function metric(name, extra) {
    if (onMetric) onMetric(name, extra || {})
  }

  function applyMode() {
    root.dataset.mode = mode
    if (mode === 'split') {
      root.style.gridTemplateColumns = `${split}fr 5px ${1 - split}fr`
    } else {
      root.style.gridTemplateColumns = ''
    }
    try { localStorage.setItem(MODE_KEY, mode) } catch (_) {}
    if (mode !== 'preview') view.requestMeasure()
    if (mode === 'split') queueSyncFromSource()
    applyFindForMode()
  }

  function enhancePreview(root) {
    root.querySelectorAll('pre').forEach((pre) => {
      if (pre.parentElement && pre.parentElement.classList.contains('notes-code')) return
      const code = pre.querySelector('code') || pre
      const cls = code.className || ''
      const lang = (cls.match(/language-([\w+-]+)/) || cls.match(/lang-([\w+-]+)/) || [])[1] || ''
      const hljs = globalThis.hljs
      if (hljs && code.textContent) {
        try {
          if (lang && typeof hljs.getLanguage === 'function' && hljs.getLanguage(lang)) {
            code.innerHTML = hljs.highlight(code.textContent, { language: lang, ignoreIllegals: true }).value
            code.classList.add('hljs')
          } else if (typeof hljs.highlightElement === 'function') {
            hljs.highlightElement(code)
          }
        } catch (_) {}
      }
      // After highlighting: make wrap mode token-atomic (no break inside `--ip`).
      wrapAtomicTokens(code)
      const wrap = document.createElement('div')
      wrap.className = 'notes-code'
      pre.parentNode.insertBefore(wrap, pre)
      const head = document.createElement('div')
      head.className = 'notes-code-head'
      const lab = document.createElement('div')
      lab.className = 'notes-code-lang'
      lab.textContent = lang
      const wrapBtn = document.createElement('button')
      wrapBtn.type = 'button'
      wrapBtn.className = 'notes-code-wrap'
      wrapBtn.textContent = '换行'
      wrapBtn.setAttribute('aria-label', '切换代码换行')
      wrapBtn.setAttribute('aria-pressed', 'false')
      const btn = document.createElement('button')
      btn.type = 'button'
      btn.className = 'notes-code-copy'
      btn.textContent = '复制'
      btn.setAttribute('aria-label', '复制代码')
      const actions = document.createElement('div')
      actions.className = 'notes-code-actions'
      actions.appendChild(wrapBtn)
      actions.appendChild(btn)
      head.appendChild(lab)
      head.appendChild(actions)
      wrap.appendChild(head)
      wrap.appendChild(pre)
    })
    tagifyPreview(root)
    // Prose and inline code wraps token-atomically as well; code fences above are
    // already guarded, so skip them (and their guards) here.
    wrapAtomicTokens(root, { skip: 'pre, .notes-tok, .notes-tag' })
  }

  function tagifyPreview(root) {
    const re = /(^|[^\w#])#([\p{L}\p{N}_/-]{1,32})/gu
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode(n) {
        const p = n.parentElement
        if (!p || p.closest('pre, code, a, .notes-tag')) return NodeFilter.FILTER_REJECT
        if (!n.nodeValue || n.nodeValue.indexOf('#') < 0) return NodeFilter.FILTER_REJECT
        return NodeFilter.FILTER_ACCEPT
      },
    })
    const nodes = []
    while (walker.nextNode()) nodes.push(walker.currentNode)
    for (const node of nodes) {
      const s = node.nodeValue
      re.lastIndex = 0
      if (!re.test(s)) continue
      re.lastIndex = 0
      const frag = document.createDocumentFragment()
      let last = 0
      let m
      while ((m = re.exec(s))) {
        const hashAt = m.index + m[1].length
        if (hashAt > last) frag.append(s.slice(last, hashAt))
        const span = document.createElement('span')
        span.className = 'notes-tag'
        span.dataset.tag = m[2]
        span.textContent = '#' + m[2]
        frag.append(span)
        last = hashAt + m[2].length + 1
      }
      if (last < s.length) frag.append(s.slice(last))
      node.parentNode.replaceChild(frag, node)
    }
  }

  function renderPreview(md, force, opts) {
    const text = String(md || '')
    if (!force && text === lastHash) return
    lastHash = text
    const t = performance.now()
    const preserveScroll = !(opts && opts.preserveScroll === false)
    const remap = !!(opts && opts.remap)
    paintingPreview = true
    const keepTop = preserveScroll ? previewEl.scrollTop : 0
    const maxBefore = Math.max(0, previewEl.scrollHeight - previewEl.clientHeight)
    const stickBottom = preserveScroll && maxBefore > 0 && (maxBefore - keepTop) < 48
    const finish = () => {
      syncCodeWrap()
      if (remap && mode === 'split') syncPreviewToSource(view, { force: true })
      else if (!preserveScroll) previewEl.scrollTop = 0
      else if (stickBottom) previewEl.scrollTop = previewEl.scrollHeight
      else previewEl.scrollTop = keepTop
      paintingPreview = false
      previewPainted = true
      if ((findSpec.query || findSpec.tokens.length) && mode === 'preview') applyPreviewFindNow()
    }
    let compiled = 0
    let reused = 0
    let blocks = []
    let compileMs = 0
    let compileOk = true
    if (text.trim()) {
      const r = compileMarkdownBlocks(text, { marked, purify: DOMPurify }, { enhance: enhancePreview })
      compileOk = !!r.ok
      blocks = r.ok ? r.blocks : []
      compiled = r.stats ? r.stats.compiled : 0
      reused = r.stats ? r.stats.reused : 0
      compileMs = r.stats && Number.isFinite(r.stats.dur_ms) ? r.stats.dur_ms : 0
    }
    const total = compiled + reused
    const ratio = total ? Math.round((reused / total) * 100) / 100 : 0
    const renderKind = firstPaintDone ? 'keystroke' : 'first'
    firstPaintDone = true
    const mdPayload = { chars: text.length, n: blocks.length, compiled, reused, ratio }
    if (text.trim()) {
      metric('notes_md_compile', { dur_ms: compileMs, value: ratio, payload: { ...mdPayload, phase: 'compile', kind: renderKind } })
      if (!compileOk) metric('notes_md_error', { ok: false, payload: { reason: 'compile', n: blocks.length } })
    }
    preview.render(blocks, {
      scrollEl: previewEl,
      keepTop: preserveScroll ? keepTop : 0,
      stickBottom,
      onPainted: finish,
    })
    const dur = performance.now() - t
    const paintMs = Math.max(0, dur - compileMs)
    metric('notes_preview_ms', {
      dur_ms: dur,
      payload: { ...mdPayload, phase: 'paint', kind: renderKind },
    })
    if (paintMs >= 4) metric('notes_preview_paint', { dur_ms: paintMs, payload: { n: blocks.length, phase: 'paint', kind: renderKind } })
    if (dur > 16) metric('notes_input_to_preview', { dur_ms: dur })
  }

  function schedulePreview(md) {
    lastMd = md
    if (previewRaf) return
    previewRaf = requestAnimationFrame(() => {
      previewRaf = 0
      renderPreview(lastMd)
    })
  }

  function insertImage(file) {
    if (!upload || !file) return
    upload(file).then((url) => {
      if (!url) return
      insertBlock(view, `![](${url})\n`)
    }).catch(() => {})
  }

  const pasteDrop = EditorView.domEventHandlers({
    paste(event) {
      const files = [...(event.clipboardData?.files || [])]
      const img = files.find((f) => /^image\//.test(f.type))
      if (img) {
        event.preventDefault()
        insertImage(img)
        return true
      }
    },
    drop(event) {
      const files = [...(event.dataTransfer?.files || [])]
      const img = files.find((f) => /^image\//.test(f.type))
      if (img) {
        event.preventDefault()
        insertImage(img)
        return true
      }
    },
  })

  // 扩展工厂：setMarkdown 需要用它重建 EditorState（换笔记时重置 undo 历史）。
  function buildExtensions() {
    return [
      lineNumbers(),
      highlightActiveLine(),
      highlightActiveLineGutter(),
      drawSelection(),
      history(),
      indentOnInput(),
      bracketMatching(),
      markdown(),
      syntaxHighlighting(appleLight, { fallback: true }),
      EditorView.lineWrapping,
      // Reserve the floating find bar's height so a hit on the first line is
      // never hidden underneath it (CodeMirror uses this for scrollIntoView).
      EditorView.scrollMargins.of(() => (findBarVisible ? { top: findBarHeight + 18 } : null)),
      notesTheme,
      pasteDrop,
      calcField,
      findField,
      atomicWrapField,
      lmGhostField,
      lmFixField,
      lmCompleter,
      lmFixer,
      lmFixGuards,
      EditorView.inputHandler.of(notesInput),
      Prec.highest(keymap.of([
        { key: 'Tab', run: acceptLmGhost },
        { key: 'Mod-ArrowRight', run: acceptLmGhostWord },
        { key: 'Mod-.', run: acceptLmFix },
        { key: 'Mod-Shift-g', run: lmCompose },
        { key: 'Tab', run: acceptCalc },
        { key: 'Tab', run: (v) => indentList(v, 1) },
        { key: 'Shift-Tab', run: (v) => indentList(v, -1) },
        { key: 'Escape', run: dismissCalc },
        { key: 'Enter', run: stampHrCheckpoint },
        { key: 'Enter', run: continueList },
        { key: 'Shift-Enter', run: continueList },
        { key: 'Mod-b', run: (v) => { wrapSelection(v, '**'); return true } },
        { key: 'Mod-i', run: (v) => { wrapSelection(v, '*'); return true } },
        { key: 'Mod-e', run: (v) => { wrapSelection(v, '`'); return true } },
        { key: 'Mod-Shift-x', run: (v) => { wrapSelection(v, '~~'); return true } },
      ])),
      keymap.of([...defaultKeymap, ...historyKeymap, indentWithTab]),
      EditorView.updateListener.of((update) => {
        if (!update.docChanged) return
        const md = update.state.doc.toString()
        lastMd = md
        schedulePreview(md)
        if (!applying && onUpdate) onUpdate(md)
        if (findSpec.query || findSpec.tokens.length) {
          const found = update.state.field(findField).ranges
          findActive = found.length ? Math.min(findActive, found.length - 1) : 0
          notifyFind(found.length, findActive)
        }
      }),
    ]
  }

  const state = EditorState.create({
    doc: lastMd,
    extensions: buildExtensions(),
  })

  const view = new EditorView({ state, parent: sourceEl })
  let unlockTimer = 0
  function lockSync() {
    syncing = true
    clearTimeout(unlockTimer)
    unlockTimer = setTimeout(() => { syncing = false }, 80)
  }

  /* Find & replace — one floating bar in the source pane. VS Code semantics
     (⌘F / ⌥⌘F, ↵ next, ⇧↵ previous, ⌥⌘↵ replace all) on the Apple Notes
     surface: solid #F6F6F8, 26px controls, hairline rules, SF type. */
  let replaceOpen = false
  const barEl = document.createElement('div')
  barEl.className = 'notes-findbar'
  barEl.hidden = true
  barEl.setAttribute('role', 'search')
  barEl.innerHTML = `
    <div class="notes-findbar-row">
      <button type="button" class="notes-findbar-btn notes-findbar-expand" data-act="replace-toggle" title="替换（⌥⌘F）" aria-label="替换" aria-expanded="false"><span class="material-symbols-outlined">chevron_right</span></button>
      <span class="notes-findbar-glyph material-symbols-outlined" aria-hidden="true">search</span>
      <input class="notes-findbar-input" type="text" placeholder="查找" aria-label="查找" autocomplete="off" spellcheck="false" />
      <span class="notes-findbar-count" aria-live="polite"></span>
      <button type="button" class="notes-findbar-opt" data-opt="case" title="区分大小写" aria-label="区分大小写" aria-pressed="false">Aa</button>
      <button type="button" class="notes-findbar-opt notes-findbar-opt-word" data-opt="word" title="全词匹配" aria-label="全词匹配" aria-pressed="false">词</button>
      <button type="button" class="notes-findbar-btn" data-act="prev" title="上一个（⇧↵）" aria-label="上一个"><span class="material-symbols-outlined">expand_less</span></button>
      <button type="button" class="notes-findbar-btn" data-act="next" title="下一个（↵）" aria-label="下一个"><span class="material-symbols-outlined">expand_more</span></button>
      <button type="button" class="notes-findbar-btn notes-findbar-close" data-act="close" title="关闭（Esc）" aria-label="关闭"><span class="material-symbols-outlined">close</span></button>
    </div>
    <div class="notes-findbar-row notes-findbar-replace" hidden>
      <span class="notes-findbar-glyph material-symbols-outlined" aria-hidden="true">find_replace</span>
      <input class="notes-findbar-input" type="text" placeholder="替换为" aria-label="替换为" autocomplete="off" spellcheck="false" />
      <button type="button" class="notes-findbar-action" data-act="replace-one" title="替换当前（↵）">替换</button>
      <button type="button" class="notes-findbar-action" data-act="replace-all" title="全部替换（⌥⌘↵）">全部</button>
    </div>`
  sourceEl.appendChild(barEl)
  const barInput = barEl.querySelector('.notes-findbar-row:not(.notes-findbar-replace) .notes-findbar-input')
  const barReplace = barEl.querySelector('.notes-findbar-replace .notes-findbar-input')
  const barCount = barEl.querySelector('.notes-findbar-count')
  const barReplaceRow = barEl.querySelector('.notes-findbar-replace')
  const barCase = barEl.querySelector('[data-opt="case"]')
  const barWord = barEl.querySelector('[data-opt="word"]')
  const barExpand = barEl.querySelector('[data-act="replace-toggle"]')

  function saveFindOption(key, on) {
    try { localStorage.setItem(key, on ? '1' : '0') } catch (_) {}
  }

  function paintFindOptions() {
    barCase.classList.toggle('is-on', findCase)
    barCase.setAttribute('aria-pressed', findCase ? 'true' : 'false')
    barWord.classList.toggle('is-on', findWord)
    barWord.setAttribute('aria-pressed', findWord ? 'true' : 'false')
  }

  function setReplaceOpen(on) {
    replaceOpen = !!on
    barReplaceRow.hidden = !replaceOpen
    barExpand.classList.toggle('is-on', replaceOpen)
    barExpand.setAttribute('aria-expanded', replaceOpen ? 'true' : 'false')
    barExpand.title = replaceOpen ? '收起替换' : '替换（⌥⌘F）'
    if (findBarVisible) {
      findBarHeight = barEl.offsetHeight || findBarHeight
      view.requestMeasure()
    }
  }

  function resetFindState() {
    findOrigin = ''
    findSpec = emptyFindSpec()
    findActive = 0
    findWantScroll = false
    previewRanges = []
    if (typeof CSS !== 'undefined' && CSS.highlights) {
      CSS.highlights.delete('cv-notes-find')
      CSS.highlights.delete('cv-notes-find-active')
    }
    view.dispatch({ effects: clearFindQuery.of(null) })
    if (barCount) {
      barCount.textContent = ''
      barCount.classList.remove('is-empty')
    }
    notifyFind(0, 0)
  }

  function runFindFromBar(opts) {
    const q = barInput.value
    findOrigin = 'bar'
    findSpec = { tokens: [], query: q, caseSensitive: findCase, wholeWord: findWord }
    findActive = 0
    findWantScroll = false
    if (!q) {
      resetFindState()
      return { total: 0, index: 0 }
    }
    if (mode === 'preview') {
      requestPreviewFind()
      return { total: previewRanges.length, index: 0 }
    }
    view.dispatch({ effects: setFindQuery.of({ spec: findSpec, active: 0 }) })
    const total = view.state.field(findField).ranges.length
    if (total && (!opts || opts.reveal !== false)) focusFindSource(0)
    else notifyFind(total, 0)
    return { total, index: 0 }
  }

  function replaceCurrent(replacement) {
    if (mode === 'preview') return { replaced: 0, total: 0, index: 0 }
    const found = view.state.field(findField)
    if (!found.ranges.length) return { replaced: 0, total: 0, index: 0 }
    const idx = Math.min(Math.max(0, findActive | 0), found.ranges.length - 1)
    const target = found.ranges[idx]
    const insert = String(replacement == null ? '' : replacement)
    view.dispatch({
      changes: { from: target.from, to: target.to, insert },
      selection: { anchor: target.from + insert.length },
      userEvent: 'input.replace',
    })
    const next = view.state.field(findField)
    const total = next.ranges.length
    let nextIdx = 0
    if (total) {
      const after = target.from + insert.length
      let at = next.ranges.findIndex((r) => r.from >= after)
      if (at < 0) at = 0
      nextIdx = at
      focusFindSource(nextIdx)
    } else {
      notifyFind(0, 0)
    }
    metric('notes_find_replace', { payload: { all: false, n: 1 } })
    return { replaced: 1, total, index: nextIdx }
  }

  function replaceAll(replacement) {
    if (mode === 'preview') return { replaced: 0, total: 0, index: 0 }
    const found = view.state.field(findField)
    const ranges = found.ranges.slice()
    if (!ranges.length) return { replaced: 0, total: 0, index: 0 }
    const insert = String(replacement == null ? '' : replacement)
    view.dispatch({
      changes: ranges.map((r) => ({ from: r.from, to: r.to, insert })),
      userEvent: 'input.replace.all',
    })
    const next = view.state.field(findField)
    const total = next.ranges.length
    findActive = 0
    if (total) focusFindSource(0)
    else notifyFind(0, 0)
    metric('notes_find_replace', { payload: { all: true, n: ranges.length } })
    return { replaced: ranges.length, total, index: 0 }
  }

  function closeFind(opts) {
    if (!barEl || barEl.hidden) return false
    barEl.hidden = true
    setFindBarVisible(false)
    resetFindState()
    if (!opts || opts.focus !== false) view.focus()
    return true
  }

  function focusFindInput() {
    if (!barEl || barEl.hidden) return false
    barInput.focus()
    barInput.select()
    return true
  }

  function setFindBarVisible(on) {
    const next = !!on
    if (findBarVisible === next) return
    findBarVisible = next
    if (next) findBarHeight = barEl.offsetHeight || findBarHeight
    view.requestMeasure()
  }

  function startFind(opts) {
    if (mode === 'preview') return false
    const options = opts || {}
    if (!barEl.hidden) {
      if (options.replace != null) setReplaceOpen(options.replace)
      focusFindInput()
      return true
    }
    if (options.prefill !== false) {
      const sel = view.state.selection.main
      if (sel && !sel.empty) {
        const picked = view.state.sliceDoc(sel.from, sel.to)
        if (picked && picked.length <= 200 && !/[\r\n]/.test(picked)) barInput.value = picked
      }
    }
    if (findOrigin && findOrigin !== 'bar') resetFindState()
    setReplaceOpen(options.replace === undefined ? replaceOpen : !!options.replace)
    paintFindOptions()
    barEl.hidden = false
    setFindBarVisible(true)
    if (barInput.value) runFindFromBar({ reveal: true })
    else resetFindState()
    requestAnimationFrame(() => { barInput.focus(); barInput.select() })
    metric('notes_find_open', { payload: { replace: replaceOpen } })
    return true
  }

  function stepFind(delta) {
    const total = mode === 'preview' ? previewRanges.length : view.state.field(findField).ranges.length
    if (!total) return { total: 0, index: 0 }
    return focusFindAt(findActive + delta)
  }

  barEl.addEventListener('click', (e) => {
    const btn = e.target.closest('button')
    if (!btn) return
    const opt = btn.dataset.opt
    if (opt === 'case' || opt === 'word') {
      if (opt === 'case') {
        findCase = !findCase
        saveFindOption(FIND_CASE_KEY, findCase)
      } else {
        findWord = !findWord
        saveFindOption(FIND_WORD_KEY, findWord)
      }
      paintFindOptions()
      barInput.focus()
      if (barInput.value) runFindFromBar({ reveal: true })
      return
    }
    switch (btn.dataset.act) {
      case 'prev':
        stepFind(-1)
        barInput.focus()
        break
      case 'next':
        stepFind(1)
        barInput.focus()
        break
      case 'replace-toggle':
        setReplaceOpen(!replaceOpen)
        if (replaceOpen) {
          barReplace.focus()
          barReplace.select()
        } else {
          barInput.focus()
        }
        break
      case 'close':
        closeFind()
        break
      case 'replace-one':
        replaceCurrent(barReplace.value)
        barReplace.focus()
        break
      case 'replace-all':
        replaceAll(barReplace.value)
        barReplace.focus()
        break
      default:
        break
    }
  })

  barInput.addEventListener('input', () => { runFindFromBar({ reveal: true }) })

  barEl.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      e.preventDefault()
      e.stopPropagation()
      closeFind()
      return
    }
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'f') {
      e.preventDefault()
      e.stopPropagation()
      focusFindInput()
      return
    }
    if (e.key !== 'Enter' || e.target.tagName !== 'INPUT') return
    e.preventDefault()
    e.stopPropagation()
    if (e.target === barReplace) {
      if (e.altKey && (e.metaKey || e.ctrlKey)) replaceAll(barReplace.value)
      else replaceCurrent(barReplace.value)
      return
    }
    stepFind(e.shiftKey ? -1 : 1)
  })

  function computePreviewRanges(spec) {
    const out = []
    if (!spec || (!spec.query && !(spec.tokens || []).length)) return out
    const walker = document.createTreeWalker(previewInner, NodeFilter.SHOW_TEXT, {
      acceptNode(n) {
        const p = n.parentElement
        if (!p || p.closest('.notes-tag') || p.closest('mark') || p.closest('.notes-code-head')) return NodeFilter.FILTER_REJECT
        if (!n.nodeValue) return NodeFilter.FILTER_REJECT
        return NodeFilter.FILTER_ACCEPT
      },
    })
    const nodes = []
    while (walker.nextNode()) nodes.push(walker.currentNode)
    for (const node of nodes) {
      const s = node.nodeValue
      for (const hit of findRanges(s, spec)) {
        const r = document.createRange()
        r.setStart(node, hit.from)
        r.setEnd(node, hit.to)
        out.push(r)
      }
    }
    return out
  }

  function paintPreviewFind(active) {
    if (typeof CSS === 'undefined' || !CSS.highlights || typeof Highlight === 'undefined') return 0
    CSS.highlights.delete('cv-notes-find')
    CSS.highlights.delete('cv-notes-find-active')
    if (!previewRanges.length) return 0
    const idx = ((active % previewRanges.length) + previewRanges.length) % previewRanges.length
    CSS.highlights.set('cv-notes-find', new Highlight(...previewRanges))
    CSS.highlights.set('cv-notes-find-active', new Highlight(previewRanges[idx]))
    return idx
  }

  function scrollPreviewRange(range) {
    if (!range) return
    let rect
    try { rect = range.getBoundingClientRect() } catch (_) { return }
    const box = previewEl.getBoundingClientRect()
    const top = previewEl.scrollTop + (rect.top - box.top) - previewEl.clientHeight * 0.32
    const max = Math.max(0, previewEl.scrollHeight - previewEl.clientHeight)
    lockSync()
    previewEl.scrollTop = Math.max(0, Math.min(max, top))
  }

  function paintFindCount(total, index) {
    if (!barCount || findOrigin !== 'bar') return
    const q = barInput ? barInput.value.trim() : ''
    if (!q) {
      barCount.textContent = ''
      barCount.classList.remove('is-empty')
      return
    }
    if (!total) {
      barCount.textContent = '无结果'
      barCount.classList.add('is-empty')
      return
    }
    const i = Math.min(Math.max(0, index | 0), total - 1)
    barCount.textContent = `${i + 1}/${total}`
    barCount.classList.remove('is-empty')
  }

  function notifyFind(total, index) {
    const state = { total: total | 0, index: index | 0 }
    if (findChangeCb) findChangeCb(state)
    paintFindCount(state.total, state.index)
  }

  function applyPreviewFindNow() {
    previewRanges = computePreviewRanges(findSpec)
    findActive = paintPreviewFind(findActive)
    if (findWantScroll && previewRanges.length) scrollPreviewRange(previewRanges[findActive])
    findWantScroll = false
    notifyFind(previewRanges.length, findActive)
  }

  function requestPreviewFind() {
    if (!previewPainted || paintingPreview) return
    applyPreviewFindNow()
  }

  function focusFindSource(i) {
    const v = view.state.field(findField)
    if (!v.ranges.length) {
      findActive = 0
      notifyFind(0, 0)
      return 0
    }
    const idx = ((i % v.ranges.length) + v.ranges.length) % v.ranges.length
    view.dispatch({
      effects: setFindQuery.of({ spec: findSpec, active: idx }),
      selection: { anchor: v.ranges[idx].from },
      scrollIntoView: true,
      userEvent: 'select.find',
    })
    findActive = idx
    notifyFind(v.ranges.length, idx)
    return idx
  }

  function focusFindAt(i) {
    if (!findSpec.query && !findSpec.tokens.length) return { total: 0, index: 0 }
    findActive = Math.max(0, i | 0)
    findWantScroll = true
    if (mode === 'preview') {
      requestPreviewFind()
      return { total: previewRanges.length, index: findActive }
    }
    const idx = focusFindSource(findActive)
    return { total: view.state.field(findField).ranges.length, index: idx }
  }

  function applyFindForMode() {
    if (!findSpec.query && !findSpec.tokens.length) return
    if (mode === 'preview') {
      if (findOrigin === 'bar') {
        closeFind({ focus: false })
        return
      }
      requestPreviewFind()
      return
    }
    view.dispatch({ effects: setFindQuery.of({ spec: findSpec, active: findActive }) })
    if (findWantScroll) {
      findWantScroll = false
      focusFindSource(findActive)
    } else {
      notifyFind(view.state.field(findField).ranges.length, findActive)
    }
  }
  function yInScroller(el, scroller) {
    const a = el.getBoundingClientRect()
    const b = scroller.getBoundingClientRect()
    return a.top - b.top + scroller.scrollTop
  }
  function previewBlocks() {
    const out = []
    for (const n of previewInner.querySelectorAll('.notes-md-block[data-source-line]')) {
      const lineFrom = Number(n.getAttribute('data-source-line'))
      if (!Number.isFinite(lineFrom) || lineFrom < 1) continue
      const endRaw = Number(n.getAttribute('data-source-end-line'))
      const lineTo = Number.isFinite(endRaw) ? Math.max(lineFrom, endRaw) : lineFrom
      const host = n.querySelector(':scope .notes-code, :scope > pre') || n.firstElementChild || n
      let y = yInScroller(host, previewEl)
      let height = host.getBoundingClientRect().height
      const pre = host.tagName === 'PRE' ? host : host.querySelector('pre')
      if (pre) {
        const cs = window.getComputedStyle(pre)
        const padTop = parseFloat(cs.paddingTop) || 0
        const padBottom = parseFloat(cs.paddingBottom) || 0
        if (host === pre) {
          y += padTop
          height = Math.max(1, height - padTop - padBottom)
        } else {
          y = yInScroller(pre, previewEl) + padTop
          height = Math.max(1, pre.getBoundingClientRect().height - padTop - padBottom)
        }
      }
      out.push({ lineFrom, lineTo, y, height: Math.max(0, height) })
    }
    return out
  }
  function sourceProgress(v) {
    const src = v.scrollDOM
    const maxSrc = Math.max(0, src.scrollHeight - src.clientHeight)
    const top = src.scrollTop
    if (top <= 2) return { line: 1, atEnd: false }
    if (maxSrc > 0 && top >= maxSrc - 2) return { line: v.state.doc.lines, atEnd: true }
    try {
      if (typeof v.lineBlockAtHeight === 'function') {
        const lb = v.lineBlockAtHeight(top)
        const line = v.state.doc.lineAt(lb.from)
        const progress = lb.height > 0 ? Math.min(1, Math.max(0, (top - lb.top) / lb.height)) : 0
        return { line: line.number + progress, atEnd: false }
      }
    } catch (_) {}
    const r = maxSrc > 0 ? top / maxSrc : 0
    return { line: 1 + r * Math.max(0, v.state.doc.lines - 1), atEnd: r >= 1 }
  }
  function syncPreviewToSource(v, opts) {
    const force = !!(opts && opts.force)
    if (mode !== 'split' || (!force && (syncing || paintingPreview))) return
    const maxPr = Math.max(0, previewEl.scrollHeight - previewEl.clientHeight)
    if (maxPr <= 0) return
    const { line, atEnd } = sourceProgress(v)
    const top = mapSourceToPreviewScroll(line, previewBlocks(), maxPr, {
      atEnd,
      lastLine: v.state.doc.lines,
    })
    if (Math.abs(previewEl.scrollTop - top) < 1) return
    if (!force) lockSync()
    previewEl.scrollTop = top
  }
  function syncSourceToPreview() {
    if (mode !== 'split' || syncing || paintingPreview) return
    const maxPr = Math.max(0, previewEl.scrollHeight - previewEl.clientHeight)
    const maxSrc = Math.max(0, view.scrollDOM.scrollHeight - view.scrollDOM.clientHeight)
    if (maxSrc <= 0) return
    const prTop = previewEl.scrollTop
    const atEnd = maxPr > 0 && prTop >= maxPr - 2
    let next
    if (prTop <= 2) next = 0
    else if (atEnd) next = maxSrc
    else {
      const frac = mapPreviewToSourceLine(prTop, previewBlocks(), maxPr, view.state.doc.lines)
      const n = Math.max(1, Math.min(view.state.doc.lines, Math.floor(frac)))
      const progress = frac - Math.floor(frac)
      try {
        const lb = view.lineBlockAt(view.state.doc.line(n).from)
        next = lb.top + progress * lb.height
      } catch (_) {
        next = ((frac - 1) / Math.max(1, view.state.doc.lines - 1)) * maxSrc
      }
    }
    next = Math.max(0, Math.min(maxSrc, next))
    if (Math.abs(view.scrollDOM.scrollTop - next) < 2) return
    lockSync()
    view.scrollDOM.scrollTop = next
  }
  function queueSyncFromSource() {
    requestAnimationFrame(() => syncPreviewToSource(view))
  }
  view.scrollDOM.addEventListener('scroll', () => syncPreviewToSource(view), { passive: true })
  previewEl.addEventListener('scroll', syncSourceToPreview, { passive: true })

  previewEl.addEventListener('click', (e) => {
    const tag = e.target.closest && e.target.closest('.notes-tag')
    if (!tag || typeof opts.onTag !== 'function') return
    opts.onTag(tag.dataset.tag || tag.textContent.replace(/^#/, ''))
  })

  splitEl.addEventListener('pointerdown', (e) => {
    if (mode !== 'split') return
    e.preventDefault()
    splitEl.setPointerCapture(e.pointerId)
    const rect = root.getBoundingClientRect()
    const move = (ev) => {
      const r = (ev.clientX - rect.left) / rect.width
      split = Math.min(0.78, Math.max(0.22, r))
      root.style.gridTemplateColumns = `${split}fr 5px ${1 - split}fr`
    }
    const up = () => {
      splitEl.removeEventListener('pointermove', move)
      splitEl.removeEventListener('pointerup', up)
      try { localStorage.setItem(SPLIT_KEY, String(split)) } catch (_) {}
      metric('notes_split_resize', { payload: { ratio: Math.round(split * 100) / 100 } })
    }
    splitEl.addEventListener('pointermove', move)
    splitEl.addEventListener('pointerup', up)
  })

  applyMode()
  schedulePreview(lastMd)
  metric('notes_editor_mount', { dur_ms: performance.now() - t0 })

  const api = {
    getMarkdown() { return view.state.doc.toString() },
    setMarkdown(md) {
      gen += 1
      const g = gen
      applying = true
      const next = String(md || '')
      // 修复 ⌘Z 跨笔记污染（2026-11-27 AFEAD4C5 事故）：切笔记/收尾 trim 的整篇替换
      // 绝不能进 undo 栈，也不能让旧笔记的 history 事件残留 —— 否则 ⌘Z 会把
      // 上一笔记的内容（或按旧笔记坐标的删改）灌进当前笔记，再被自动保存固化。
      // EditorView.setState() 重建 state，undo 历史随之清零；光标钳制到新文长度。
      const prevHead = view.state.selection.main.head
      view.setState(EditorState.create({
        doc: next,
        selection: EditorSelection.cursor(Math.min(Math.max(0, prevHead), next.length)),
        extensions: buildExtensions(),
      }))
      // setState 换掉字段实例：查找栏若开着，重放到新文档上。
      if (findSpec.query || findSpec.tokens.length) {
        view.dispatch({ effects: setFindQuery.of({ spec: findSpec, active: findActive }) })
      }
      lastMd = next
      renderPreview(next, true, { preserveScroll: false, remap: true })
      const clear = () => { if (g === gen) applying = false }
      queueMicrotask(clear)
      requestAnimationFrame(clear)
    },
    destroy() {
      if (previewRaf) cancelAnimationFrame(previewRaf)
      previewRaf = 0
      clearTimeout(unlockTimer)
      preview.unmount()
      view.destroy()
      root.replaceChildren()
    },
    setMode(next) {
      if (!MODES.includes(next) || next === mode) return
      mode = next
      applyMode()
      metric('notes_mode', { payload: { mode } })
    },
    getMode() { return mode },
    cycleMode() {
      const i = MODES.indexOf(mode)
      api.setMode(MODES[(i + 1) % MODES.length])
    },
    command(name) {
      if (mode === 'preview') return
      switch (name) {
        case 'h1': prefixLines(view, '# '); break
        case 'h2': prefixLines(view, '## '); break
        case 'h3': prefixLines(view, '### '); break
        case 'bold': wrapSelection(view, '**'); break
        case 'italic': wrapSelection(view, '*'); break
        case 'strike': wrapSelection(view, '~~'); break
        case 'code': wrapSelection(view, '`'); break
        case 'ul': prefixLines(view, '- '); break
        case 'ol': prefixLines(view, '1. '); break
        case 'quote': prefixLines(view, '> '); break
        case 'link': wrapSelection(view, '[', '](url)'); break
        case 'hr': insertBlock(view, '\n' + hrStampBlock()); break
        case 'table': insertBlock(view, '\n| 列 | 列 |\n| --- | --- |\n|  |  |\n'); break
        case 'codeblock': insertBlock(view, '\n```\n\n```\n'); break
        default: break
      }
    },
    focus() { view.focus() },
    find(tokens) {
      const list = (tokens || []).filter(Boolean)
      if (!barEl.hidden) {
        barEl.hidden = true
        setFindBarVisible(false)
      }
      findOrigin = 'sidebar'
      findSpec = { tokens: list, query: '', caseSensitive: false, wholeWord: false }
      findActive = 0
      findWantScroll = false
      if (!list.length) {
        resetFindState()
        return { total: 0 }
      }
      if (mode === 'preview') {
        requestPreviewFind()
        return { total: previewRanges.length }
      }
      view.dispatch({ effects: setFindQuery.of({ spec: findSpec, active: 0 }) })
      const total = view.state.field(findField).ranges.length
      notifyFind(total, 0)
      return { total }
    },
    findText(query, opts) {
      const options = opts || {}
      const q = query == null ? '' : String(query)
      findOrigin = 'bar'
      findSpec = {
        tokens: [],
        query: q,
        caseSensitive: options.caseSensitive == null ? findCase : !!options.caseSensitive,
        wholeWord: options.wholeWord == null ? findWord : !!options.wholeWord,
      }
      findActive = 0
      findWantScroll = false
      if (!q) {
        resetFindState()
        return { total: 0, index: 0 }
      }
      if (mode === 'preview') {
        requestPreviewFind()
        return { total: previewRanges.length, index: 0 }
      }
      view.dispatch({ effects: setFindQuery.of({ spec: findSpec, active: 0 }) })
      const total = view.state.field(findField).ranges.length
      if (total) focusFindSource(0)
      else notifyFind(0, 0)
      return { total, index: 0 }
    },
    focusMatch(i) { return focusFindAt(i) },
    stepFind(delta) { return stepFind(delta) },
    replaceCurrent(replacement) { return replaceCurrent(replacement) },
    replaceAll(replacement) { return replaceAll(replacement) },
    startFind(opts) { return startFind(opts) },
    isFindOpen() { return !!(barEl && !barEl.hidden) },
    focusFind() { return focusFindInput() },
    closeFind(opts) { return closeFind(opts) },
    clearFind(opts) {
      if (barEl) barEl.hidden = true
      setFindBarVisible(false)
      resetFindState()
      if (opts && opts.focus) view.focus()
      return { total: 0 }
    },
    onFindChange(cb) { findChangeCb = typeof cb === 'function' ? cb : null },
  }
  return api
}

globalThis.ClipNotesEditor = { mount }
