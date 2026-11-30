/**
 * 输入纠错的前端判定层：决定"要不要问后端"，以及"问哪个词"。
 *
 * 设计原则（对齐 macOS 拼写检查，而不是"能提示就提示"）：
 * 1. 只在散文里判：代码块 / 行内代码 / 路径 / 命令 / 标识符一律不判。
 * 2. 只对完整词判：中文没有空格，2 字窗口常常横跨词边界（"靠本机" → "考本机"），
 *    因此中文只把"分隔符前恰好两个字"当作候选，且后端还有稀有字门禁再筛一次。
 * 3. 永不自动改：本模块只返回范围，采纳与否由用户决定。
 */

const CJK = '\\u3400-\\u4dbf\\u4e00-\\u9fff'
const CJK_RE = new RegExp(`[${CJK}]`)
const SEPARATOR_RE = new RegExp(
  `[\\s，。、；：！？,.;:!?…·"'\`）)\\]}】》”’]`,
)

/** 词左侧出现这些字符 → 它是路径 / 命令 / 代码 / 链接的一部分，不是散文词 */
const LEFT_BLOCK = /[`/\\@#$=([{<>|&*#_\-~^+%@]/
/** 词右侧紧跟这些字符 → 同上 */
const RIGHT_BLOCK = /[`/\\=(\[<:|]/

export function isCjk(ch) {
  return !!ch && CJK_RE.test(ch)
}

/** 会被记住的"忽略"词表（用户按 Esc 忽略过的词，永不再问） */
const IGNORE_KEY = 'clipvault.notes.spellIgnore'
const IGNORE_MAX = 400

function storageOf(opts) {
  if (opts && opts.storage) return opts.storage
  try {
    return globalThis.localStorage || null
  } catch (_) {
    return null
  }
}

export function loadIgnored(opts) {
  const st = storageOf(opts)
  if (!st) return new Set()
  try {
    const raw = st.getItem(IGNORE_KEY)
    if (!raw) return new Set()
    const arr = JSON.parse(raw)
    return new Set(Array.isArray(arr) ? arr.filter((w) => typeof w === 'string') : [])
  } catch (_) {
    return new Set()
  }
}

export function ignoreWord(word, opts) {
  if (!word) return
  const st = storageOf(opts)
  if (!st) return
  const set = loadIgnored(opts)
  set.add(String(word).toLowerCase())
  try {
    st.setItem(IGNORE_KEY, JSON.stringify([...set].slice(-IGNORE_MAX)))
  } catch (_) {}
}

/**
 * 光标前刚敲完一个分隔符时，判断这个分隔符前面的词要不要送去纠错。
 *
 * @param {object} p
 * @param {string} p.before  当前行内、光标之前的文本（含刚输入的分隔符）
 * @param {string} [p.after] 当前行内、光标之后的文本
 * @param {boolean} [p.inCode] 光标是否在代码块 / 行内代码里
 * @param {Set<string>} [p.ignored] 用户忽略过的词
 * @returns {{start:number,end:number,word:string,kind:'latin'|'cjk'}|null}
 *   start/end 是 `before` 内的下标（end = 词后第一个字符，即分隔符位置）
 */
export function proseTarget(p) {
  const before = typeof p?.before === 'string' ? p.before : ''
  const after = typeof p?.after === 'string' ? p.after : ''
  if (p?.inCode) return null
  if (!before) return null
  // 刚敲的必须是分隔符：Apple 的拼写检查也只在词完整时判
  if (!SEPARATOR_RE.test(before[before.length - 1])) return null
  const body = before.slice(0, -1)

  // 中文：只取末尾两个字（更长的窗口必然横跨词边界）
  const cjk = new RegExp(`([${CJK}]{2})$`).exec(body)
  if (cjk) {
    const word = cjk[1]
    const start = body.length - word.length
    return verdict({ word, start, kind: 'cjk', body, after, p })
  }

  // 拉丁：整词（两侧都不能沾代码符号）
  const lat = /([A-Za-z]{3,})$/.exec(body)
  if (!lat) return null
  const word = lat[1]
  const start = body.length - word.length
  return verdict({ word, start, kind: 'latin', body, after, p })
}

function verdict({ word, start, kind, body, after, p }) {
  const left = start > 0 ? body[start - 1] : ''
  if (left && LEFT_BLOCK.test(left)) return null
  const right = after && after.length ? after[0] : ''
  if (right && RIGHT_BLOCK.test(right)) return null
  if (kind === 'latin') {
    // 只判全小写散文词：驼峰/常量/带数字的标识符不是拼写错误；
    // 大写开头的词按专有名词优先不打扰（`Autolink`、`ClipVault` 都不是错词）
    if (!/^[a-z]{2,}$/.test(word)) return null
  } else {
    if (new Set(word).size === 1) return null // "的的" / "了了" 这类叠字不判
  }
  const ignored = p?.ignored
  if (ignored && typeof ignored.has === 'function' && ignored.has(word.toLowerCase())) return null
  return { start, end: start + word.length, word, kind }
}

/** 采纳建议：只替换原词范围，光标停在替换词末尾 */
export function applyFix(doc, fix, good) {
  if (!fix || !good) return null
  if (doc.slice(fix.start, fix.end) !== fix.word) return null
  return {
    from: fix.start,
    to: fix.end,
    insert: good,
    anchor: fix.start + good.length,
  }
}
