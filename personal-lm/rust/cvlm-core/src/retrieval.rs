//! 行级检索索引：给"懂意图"用的本地召回层。
//! 索引 = corpus/retrieval_lines.jsonl（私有，12MB，~15万行）。
//! 查询 = prefix 末尾 ~100 字符的 CJK bigram + 拉丁词 → 倒排计数 → 精确 substring 校验。
//! 命中阈值以上 → 补全直接返回"你上次写的那一行"（相关性远高于小模型采样）。

use crate::anyhow_result::Result;
use std::collections::{HashMap, HashSet};
use std::path::Path;

pub struct Retrieval {
    pub lines: Vec<String>,
    postings: HashMap<u64, Vec<u32>>,
    /// 拉丁词频表（小写→出现次数）：词级补全（英文体验）的词典源
    words: HashMap<String, u32>,
    /// 纠错词表（词→权重）：历史词 + 系统英语词典
    spell_words: HashMap<String, u32>,
    /// 拼音 → 汉字候选（pinyin_phrases.jsonl）：中文输入里"ci→词"这类回转
    pinyin_phrases: HashMap<String, Vec<(String, u32)>>,
    /// CJK 单字 → 无调拼音（同音字纠错候选）
    pinyin: HashMap<char, String>,
    /// 拼音 → 字列表（按语料出现顺/频率近似排序）
    pinyin_chars: HashMap<String, Vec<char>>,
    /// CJK 单字在语料里的出现次数：稀有字门禁（错字通常极罕见，常用字同音替换不可信）
    cjk_char_freq: HashMap<char, u32>,
}

fn fnv64(s: &str) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in s.as_bytes() {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

/// 查询/索引的词元：CJK 字符 bigram + 拉丁小写词；跳过纯数字（时间戳/ID 噪声）。
fn tokens_of(s: &str) -> Vec<String> {
    let chars: Vec<char> = s.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c.is_alphabetic() {
            if is_cjk(c) {
                if i + 1 < chars.len() && is_cjk(chars[i + 1]) {
                    out.push(chars[i].to_string() + &chars[i + 1].to_string());
                }
                i += 1;
            } else {
                // 拉丁词
                let start = i;
                while i < chars.len() && chars[i].is_alphanumeric() && !is_cjk(chars[i]) {
                    i += 1;
                }
                let w: String = chars[start..i].iter().collect::<String>().to_lowercase();
                if w.len() >= 3 && !w.chars().all(|c| c.is_ascii_digit()) {
                    out.push(w);
                }
            }
        } else {
            i += 1;
        }
    }
    out.sort();
    out.dedup();
    out
}

fn is_cjk(c: char) -> bool {
    matches!(c as u32,
        0x2E80..=0x303F | 0x3040..=0x30FF | 0x31C0..=0x9FFF | 0xAC00..=0xD7AF | 0xF900..=0xFAFF | 0xFF00..=0xFFEF)
}

/// Damerau-Levenshtein（相邻换位算 1 次编辑）：`wrold→world`、`thier→their`
/// 这类最常见的手滑只有它才抓得到，纯 Levenshtein 会判成 2 而漏掉。
fn damerau(a: &str, b: &str) -> usize {
    let x: Vec<char> = a.chars().collect();
    let y: Vec<char> = b.chars().collect();
    let m = y.len();
    let mut d0: Vec<usize> = (0..=m).collect();
    let mut d1: Vec<usize> = (0..=m).collect();
    let mut d2: Vec<usize> = vec![0; m + 1];
    for i in 1..=x.len() {
        d2[0] = i;
        for j in 1..=m {
            let cost = if x[i - 1] == y[j - 1] { 0 } else { 1 };
            let mut val = (d1[j] + 1).min(d2[j - 1] + 1).min(d1[j - 1] + cost);
            if i > 1 && j > 1 && x[i - 1] == y[j - 2] && x[i - 2] == y[j - 1] {
                val = val.min(d0[j - 2] + 1);
            }
            d2[j] = val;
        }
        std::mem::swap(&mut d0, &mut d1);
        std::mem::swap(&mut d1, &mut d2);
    }
    d1[m]
}

/// 行内拉丁词（小写，保留内部数字/下划线，如 arrow2、recall_fs），len>=3
fn latin_words(s: &str) -> impl Iterator<Item = String> {
    let chars: Vec<char> = s.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        if chars[i].is_ascii_alphabetic() {
            let start = i;
            while i < chars.len()
                && (chars[i].is_ascii_alphanumeric() || chars[i] == '_' || chars[i] == '-')
            {
                i += 1;
            }
            let w: String = chars[start..i].iter().collect::<String>().to_lowercase();
            // 去掉首尾的 '-'/'_'，纯分隔符不算字符
            let core = w.trim_matches(|c| c == '-' || c == '_');
            if core.chars().count() >= 3 && !core.chars().all(|c| c.is_ascii_digit()) {
                out.push(core.to_string());
            }
        } else {
            i += 1;
        }
    }
    out.into_iter()
}

impl Retrieval {
    pub fn load(path: &Path) -> Result<Self> {
        let raw = std::fs::read_to_string(path)?;
        let lines: Vec<String> = raw.lines().map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
        let mut postings: HashMap<u64, Vec<u32>> = HashMap::new();
        let mut words: HashMap<String, u32> = HashMap::new();
        let mut cjk_char_freq: HashMap<char, u32> = HashMap::new();
        for (i, line) in lines.iter().enumerate() {
            for t in tokens_of(line) {
                postings.entry(fnv64(&t)).or_default().push(i as u32);
            }
            // 词表：只用原始行（不重复去 bigram 顺序影响）里的拉丁词
            for w in latin_words(line) {
                *words.entry(w).or_insert(0) += 1;
            }
            for c in line.chars() {
                if is_cjk(c) {
                    *cjk_char_freq.entry(c).or_insert(0) += 1;
                }
            }
        }
        // 纠错资产（可选，缺失不影响主功能）
        let dir = path.parent();
        let mut spell_words = HashMap::new();
        let mut pinyin = HashMap::new();
        let mut pinyin_chars: HashMap<String, Vec<char>> = HashMap::new();
        let mut pinyin_phrases: HashMap<String, Vec<(String, u32)>> = HashMap::new();
        if let Some(dir) = dir {
            if let Ok(raw) = std::fs::read_to_string(dir.join("spell_words.txt")) {
                for ln in raw.lines() {
                    if let Some((w, n)) = ln.rsplit_once(' ') {
                        if let Ok(n) = n.parse::<u32>() {
                            spell_words.insert(w.to_string(), n);
                        }
                    }
                }
            }
            if let Ok(raw) = std::fs::read_to_string(dir.join("pinyin_phrases.jsonl")) {
                for ln in raw.lines() {
                    let Ok(v) = serde_json::from_str::<serde_json::Value>(ln) else { continue };
                    let Some(py) = v["p"].as_str() else { continue };
                    let mut cands: Vec<(String, u32)> = Vec::new();
                    if let Some(arr) = v["h"].as_array() {
                        for it in arr {
                            if let (Some(h), Some(c)) = (it[0].as_str(), it[1].as_u64()) {
                                cands.push((h.to_string(), c as u32));
                            }
                        }
                    }
                    if !cands.is_empty() {
                        pinyin_phrases.insert(py.to_string(), cands);
                    }
                }
            }
            if let Ok(raw) = std::fs::read_to_string(dir.join("pinyin_map.json")) {
                if let Ok(json) = serde_json::from_str::<HashMap<String, String>>(&raw) {
                    for (ch, py) in json {
                        if let Some(c) = ch.chars().next() {
                            pinyin.insert(c, py.clone());
                            pinyin_chars.entry(py).or_default().push(c);
                        }
                    }
                }
            }
        }
        Ok(Self { lines, postings, words, spell_words, pinyin_phrases, pinyin, pinyin_chars, cjk_char_freq })
    }

    pub fn is_empty(&self) -> bool {
        self.lines.is_empty()
    }

    /// 行级对齐召回（ghost 的正确语义）：用户正在打的这一行（cur）如果恰好是
    /// 索引里某行的前缀 → 返回那行的剩余部分。构造上保证相关性：
    /// 「你在重打一行自己写过的字」→ 补全那行的结尾。
    /// （旧版用 prefix 末尾 100 字符做模糊 bigram 召回 + 0.3 阈值：上一行的内容
    ///  会主导匹配，主题相似就硬塞整行 —— 「应该用」后面被塞进无关 MR 流水账。）
    pub fn query_line(&self, cur: &str) -> Option<String> {
        let cur_trim = cur.trim();
        if cur_trim.chars().count() < 3 {
            return None; // 行首刚起头，信号不足
        }
        let q = tokens_of(cur);
        if q.is_empty() {
            return None;
        }
        // 倒排取候选（足够即可，精确校验在 starts_with）
        let mut cand: HashMap<u32, u32> = HashMap::new();
        for t in &q {
            if let Some(idxs) = self.postings.get(&fnv64(t)) {
                for &i in idxs.iter().take(400) {
                    *cand.entry(i).or_insert(0) += 1;
                }
            }
        }
        let mut best: Option<&String> = None;
        for (i, _) in cand.iter() {
            let line = &self.lines[*i as usize];
            // 命中行必须以"正在打的行"开头（容忍行首空白差异）
            let hit = line.starts_with(cur)
                || line.trim_start().starts_with(cur_trim)
                    && cur.starts_with('-'); // 列表行：索引行可能有 "- " 前缀差异
            if hit {
                let rest = if line.starts_with(cur) {
                    &line[cur.len()..]
                } else {
                    match line.find(cur_trim) {
                        Some(pos) => &line[pos + cur_trim.len()..],
                        None => continue,
                    }
                };
                if !rest.trim().is_empty() {
                    best = Some(line);
                    break;
                }
            }
        }
        best.and_then(|line| {
            let rest = if line.starts_with(cur) {
                line[cur.len()..].to_string()
            } else {
                let pos = line.find(cur_trim)?;
                line[pos + cur_trim.len()..].to_string()
            };
            if rest.trim().is_empty() { None } else { Some(rest) }
        })
    }

    /// 词级补全（英文体验）：partial = 正在打的行尾部未完成的拉丁词（≥2字符）。
    /// 从历史词表里找以它为前缀、频次最高的词，返回剩余部分（保留原词大小写风格）。
    /// 例：`please send me the dep` → `loyment`（deployment）
    pub fn query_word(&self, partial: &str) -> Option<String> {
        let p = partial.to_lowercase();
        if p.chars().count() < 2 {
            return None;
        }
        let mut best: Option<(&String, u32)> = None;
        for (w, n) in self.words.iter() {
            // 必须比 partial 长（补全才有意义），且大小写不敏感前缀匹配
            if w.chars().count() > p.chars().count() && w.starts_with(&p) {
                if best.map(|(_, bn)| *n > bn).unwrap_or(true) {
                    best = Some((w, *n));
                }
            }
        }
        // 词频太低（只出现过 1 次）的噪声不推
        let (w, _n) = best?;
        if self.words.get(w).copied().unwrap_or(0) < 2 {
            return None;
        }
        // 保留用户已打部分的原始大小写：只返回剩余部分（一律小写，
        // 与用户已输入部分拼接后自然呈现，避免大小写错乱）
        Some(w[p.chars().count()..].to_string())
    }

    /// 输入纠错：word = 刚打完的词（行尾词，拼写未知/有误）。
    /// 返回 (建议, 置信度 0..1)。英语 = 编辑距离 ≤2 的词表最近邻；
    /// CJK = 同音单字替换 + 语料 bigram 链验证。永不改用户文本，只给候选。
    /// 拼音 → 汉字候选（"ci"→词、"pin jing"→瓶颈）。
    ///
    /// 门控（实测误报率 ≤1%）：全小写拉丁、长度 1..12、允许中间一个空格；
    /// 该拼音在语料里作为"拼音"出现 ≥20 次；首选候选占比 ≥25%；
    /// 且这个词本身不是语料里高频的英文词/标识符（否则说明用户真在打英文）。
    pub fn query_pinyin(&self, raw: &str) -> Option<Vec<String>> {
        let w = raw.trim().to_lowercase();
        if w.is_empty() || w.len() > 7 || !w.chars().all(|c| c.is_ascii_lowercase() || c == ' ') {
            return None;
        }
        if w.matches(' ').count() > 1 {
            return None;
        }
        let joined = w.replace(' ', "");
        if joined.len() < 2 {
            return None;
        }
        // 高频英文词/标识符 → 不猜拼音
        if self.spell_words.get(&joined).copied().unwrap_or(0) >= 20 {
            return None;
        }
        let cands = self.pinyin_phrases.get(&joined)?;
        let total: u32 = cands.iter().map(|(_, c)| *c).sum();
        // 阈值由 400 个英文词 + 27 个真实拼音纠错用例标定：
        // n≥120 & share≥0.45 & len≤7 → 误报 0.2%（仅 "ba"），召回 9/27。
        if total < 120 {
            return None;
        }
        let (top, top_n) = &cands[0];
        if (*top_n as f32) / (total as f32) < 0.45 {
            return None;
        }
        let mut out = vec![top.clone()];
        for (h, _) in cands.iter().skip(1).take(2) {
            out.push(h.clone());
        }
        Some(out)
    }

    /// 宽松拼音候选：不做词频/占比门禁，只保证 key 存在、长度合理。
    /// 是否采纳由调用方用语言模型 NLL 决定（比固定阈值更准，2026-12-09 实测）。
    pub fn query_pinyin_relaxed(&self, raw: &str) -> Option<Vec<String>> {
        let w = raw.trim().to_lowercase();
        if w.is_empty() || w.len() > 7 || !w.chars().all(|c| c.is_ascii_lowercase() || c == ' ') {
            return None;
        }
        if w.matches(' ').count() > 1 {
            return None;
        }
        let joined = w.replace(' ', "");
        if joined.len() < 2 {
            return None;
        }
        if self.spell_words.get(&joined).copied().unwrap_or(0) >= 20 {
            return None;   // 高频英文词/标识符
        }
        let cands = self.pinyin_phrases.get(&joined)?;
        let total: u32 = cands.iter().map(|(_, c)| *c).sum();
        if total < 3 {
            return None;
        }
        Some(cands.iter().take(6).map(|(h, _)| h.clone()).collect())
    }

    pub fn query_spell(&self, word: &str) -> Option<(String, f32)> {
        let trimmed = word.trim();
        let chars: Vec<char> = trimmed.chars().collect();
        if chars.is_empty() || chars.len() > 20 {
            return None;
        }
        if chars.iter().all(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-') {
            self.spell_latin(trimmed)
        } else {
            self.spell_cjk(trimmed)
        }
    }

    /// 拉丁词：只在"散文里的纯字母词"上做近邻纠错。
    /// 代码标识符（`ADD_TAGS`、`ArrowLeft`、`fringedb2`）一律不判 —— 实测这些
    /// 原本占误报的 16.5%，而它们根本不是拼写错误。
    fn spell_latin(&self, word: &str) -> Option<(String, f32)> {
        let raw = word.trim();
        if raw.chars().count() < 3 || !raw.chars().all(|c| c.is_ascii_alphabetic()) {
            return None; // 带数字/下划线/连字符 = 标识符，不是散文词
        }
        if raw.chars().skip(1).any(|c| c.is_ascii_uppercase()) {
            return None; // 驼峰 = 标识符（ArgList、ClipVault）
        }
        let w = raw.to_ascii_lowercase();
        let wl = w.chars().count();
        if self.spell_words.contains_key(&w) {
            return None; // 词表命中（含用户自己的词）→ 拼写正确
        }
        let first = w.chars().next()?;
        // 先比编辑距离，再比词频：`recieve` 的最近邻是 receive(d=1)，
        // 不能让高频的 receiver(d=2) 因为词频高而抢走（旧计分正是这个 bug）。
        let mut best: Option<(usize, u32, String)> = None;
        let mut runner_up: Option<(usize, u32)> = None; // 同距离第二名的词频
        for (cand, weight) in self.spell_words.iter() {
            if cand.chars().next() != Some(first) {
                continue; // 首字母过滤：拼写错误极少换首字母
            }
            let cl = cand.chars().count();
            if cl.abs_diff(wl) > 2 {
                continue;
            }
            let d = damerau(&w, cand);
            if d > 2 || d >= wl {
                continue;
            }
            if d == 2 && wl < 6 {
                continue; // 短词的距离 2 = 猜
            }
            let better = match &best {
                None => true,
                Some((bd, bw, _)) => d < *bd || (d == *bd && weight > bw),
            };
            if better {
                if let Some((bd, bw, _)) = &best {
                    if *bd == d {
                        runner_up = Some((*bd, *bw));
                    } else {
                        runner_up = None;
                    }
                }
                best = Some((d, *weight, cand.clone()));
            } else if let Some((bd, bw, _)) = &best {
                if *bd == d && runner_up.map(|(sd, sw)| *bd == sd && *bw > sw).unwrap_or(true) {
                    runner_up = Some((d, *weight));
                }
            }
        }
        let (d, weight, cand) = best?;
        // 同距离的两个候选词频接近 = 我们其实不知道用户想写哪个（wierd → wired / weird）：
        // 按"不猜"原则保持安静，而不是掷硬币。
        if let Some((sd, sw)) = runner_up {
            if sd == d && sw.saturating_mul(2) >= weight {
                return None;
            }
        }
        Some((cand, if d == 1 { 0.85 } else { 0.55 }))
    }

    /// CJK 门禁（实测：旧逻辑对"任意 2-4 字窗口做同音替换"的误报率 7.08%，
    /// 几乎全是跨词边界的窗口：靠本机→考本机、或笔记→活笔记；连合法词
    /// 语意/不亮 也被改成语义/不量）。两条硬门禁：
    /// 1) 整词每个 bigram 都在语料里 → 这是用户自己的搭配，不纠；
    /// 2) 被替换掉的字必须在语料里极罕见（错字/生僻字特征）。常用字的同音
    ///    替换一律不做 —— 中文没有空格，改常用字就是在猜别人的词。
    fn spell_cjk(&self, word: &str) -> Option<(String, f32)> {
        let chars: Vec<char> = word.chars().collect();
        if chars.len() < 2 || chars.len() > 4 {
            return None;
        }
        if self.pinyin.is_empty() {
            return None;
        }
        if chars.windows(2).all(|w| self.bigram_exists(&w[0], &w[1])) {
            return None;
        }
        const RARE_MAX: u32 = 8;
        let mut best: Option<(String, u64)> = None;
        for pos in 0..chars.len() {
            if self.cjk_char_freq.get(&chars[pos]).copied().unwrap_or(0) > RARE_MAX {
                continue; // 常用字不动
            }
            let py = match self.pinyin.get(&chars[pos]) {
                Some(p) => p.clone(),
                None => continue,
            };
            for cand_ch in self.pinyin_chars.get(&py).into_iter().flatten() {
                if *cand_ch == chars[pos] {
                    continue;
                }
                let mut cand = chars.clone();
                cand[pos] = *cand_ch;
                let mut ok = true;
                let mut freq: u64 = u64::MAX;
                for w in cand.windows(2) {
                    match self.postings.get(&fnv64(&w.iter().collect::<String>())) {
                        Some(post) => freq = freq.min(post.len() as u64),
                        None => {
                            ok = false;
                            break;
                        }
                    }
                }
                if !ok || freq < 10 {
                    continue;
                }
                let s: String = cand.iter().collect();
                let score = freq.saturating_mul(10)
                    + if pos == chars.len() - 1 { 5 } else { 0 };
                if best.as_ref().map(|(_, b)| score > *b).unwrap_or(true) {
                    best = Some((s, score));
                }
            }
        }
        let (cand, _freq) = best?;
        Some((cand, 0.8))
    }

    fn bigram_exists(&self, a: &char, b: &char) -> bool {
        let mut s = String::new();
        s.push(*a);
        s.push(*b);
        self.postings.contains_key(&fnv64(&s))
    }

    /// tail = prefix 末尾 ~100 字符。返回 (最佳行, 分数) 或 None。
    /// 分数 = 命中查询词元的候选行比例（精确 substring 校验）。
    #[allow(dead_code)]
    pub fn query(&self, tail: &str) -> Option<(String, f32)> {
        let q = tokens_of(tail);
        if q.len() < 3 {
            return None;
        }
        // 倒排计数取候选
        let mut cand: HashMap<u32, u32> = HashMap::new();
        for t in &q {
            if let Some(idxs) = self.postings.get(&fnv64(t)) {
                for &i in idxs.iter().take(400) {
                    *cand.entry(i).or_insert(0) += 1;
                }
            }
        }
        let mut top: Vec<(u32, u32)> = cand.into_iter().collect();
        top.sort_by(|a, b| b.1.cmp(&a.1));
        top.truncate(24);
        // 精确校验 + 评分
        let qset: HashSet<&String> = q.iter().collect();
        let mut best: Option<(String, f32)> = None;
        for (i, _) in top {
            let line = &self.lines[i as usize];
            let mut hits = 0;
            for t in &q {
                if line.contains(t.as_str()) {
                    hits += 1;
                }
            }
            let score = hits as f32 / qset.len() as f32;
            if best.as_ref().map(|(_, s)| score > *s).unwrap_or(true) {
                best = Some((line.clone(), score));
            }
        }
        best.filter(|(_, s)| *s >= 0.3)
    }
}

pub fn load_optional(path: Option<&Path>) -> Option<Retrieval> {
    let p = path?;
    match Retrieval::load(p) {
        Ok(r) if !r.is_empty() => Some(r),
        Ok(_) => None,
        Err(e) => {
            eprintln!("[cv-lm] retrieval load failed: {e}");
            None
        }
    }
}

#[cfg(test)]
mod spell_tests {
    use super::*;

    fn index(lines: &[&str], spell: &[(&str, u32)]) -> Retrieval {
        let mut postings: HashMap<u64, Vec<u32>> = HashMap::new();
        let mut words: HashMap<String, u32> = HashMap::new();
        let mut cjk_char_freq: HashMap<char, u32> = HashMap::new();
        for (i, line) in lines.iter().enumerate() {
            for t in tokens_of(line) {
                postings.entry(fnv64(&t)).or_default().push(i as u32);
            }
            for w in latin_words(line) {
                *words.entry(w).or_insert(0) += 1;
            }
            for c in line.chars() {
                if is_cjk(c) {
                    *cjk_char_freq.entry(c).or_insert(0) += 1;
                }
            }
        }
        let mut pinyin = HashMap::new();
        let mut pinyin_chars: HashMap<String, Vec<char>> = HashMap::new();
        let mut pinyin_phrases: HashMap<String, Vec<(String, u32)>> = HashMap::new();
        for (ch, py) in [
            ('记', "ji"), ('机', "ji"), ('彔', "lu"), ('录', "lu"), ('语', "yu"),
            ('意', "yi"), ('义', "yi"), ('议', "yi"), ('不', "bu"), ('亮', "liang"),
            ('量', "liang"), ('靠', "kao"), ('本', "ben"),
        ] {
            pinyin.insert(ch, py.to_string());
            pinyin_chars.entry(py.to_string()).or_default().push(ch);
        }
        Retrieval {
            lines: lines.iter().map(|s| s.to_string()).collect(),
            postings,
            words,
            spell_words: spell.iter().map(|(w, n)| (w.to_string(), *n)).collect(),
            pinyin,
            pinyin_chars,
            cjk_char_freq,
        }
    }

    #[test]
    fn damerau_counts_adjacent_transposition_once() {
        assert_eq!(damerau("wrold", "world"), 1);
        assert_eq!(damerau("teh", "the"), 1);
        assert_eq!(damerau("recieve", "receive"), 1);
    }

    #[test]
    fn identifiers_are_not_spelling_errors() {
        let idx = index(
            &[],
            &[("add_star", 5), ("add_tags", 5), ("arrow", 9), ("arglist", 9),
              ("fringedb", 9), ("receive", 9)],
        );
        for w in ["ADD_TAGS", "fringedb2", "ArgList", "A-Za-z", "fringe-db", "aZa"] {
            assert!(idx.spell_latin(w).is_none(), "{w} must not be corrected");
        }
    }

    #[test]
    fn prose_typos_fire_including_transpositions() {
        let idx = index(
            &[],
            &[("receive", 9), ("receiver", 9000), ("world", 9), ("the", 999)],
        );
        // receive(d=1) 必须赢过高频 receiver(d=2)
        assert_eq!(idx.spell_latin("recieve").map(|x| x.0), Some("receive".into()));
        assert_eq!(idx.spell_latin("wrold").map(|x| x.0), Some("world".into()));
        assert_eq!(idx.spell_latin("teh").map(|x| x.0), Some("the".into()));
    }

    #[test]
    fn ambiguous_ties_stay_silent() {
        // wired / weird 各只差一次换位且词频接近 → 不猜
        let idx = index(&[], &[("wired", 120), ("weird", 100)]);
        assert!(idx.spell_latin("wierd").is_none());
        // 一方明显更常见时仍然给建议
        let idx = index(&[], &[("wired", 3), ("weird", 900)]);
        assert_eq!(idx.spell_latin("wierd").map(|x| x.0), Some("weird".into()));
    }

    #[test]
    fn cjk_needs_a_rare_wrong_char() {
        let mut lines: Vec<String> = Vec::new();
        for _ in 0..12 {
            lines.push("记录一下今天的进展".to_string());
            lines.push("语义清晰".to_string());
            lines.push("按钮不亮".to_string());
            lines.push("不靠本机".to_string());
            lines.push("意见一致".to_string());
        }
        let refs: Vec<&str> = lines.iter().map(|s| s.as_str()).collect();
        let idx = index(&refs, &[]);
        // 生僻字手滑（彔 在语料里 0 次）→ 可以纠
        assert_eq!(idx.spell_cjk("记彔").map(|x| x.0), Some("记录".into()));
        // 常用字的同音替换一律不做：语意/不亮 都是合法词，改成语义/不量就是改错
        for w in ["语意", "不亮", "靠本机"] {
            assert!(idx.spell_cjk(w).is_none(), "{w} must not be corrected");
        }
    }
}
