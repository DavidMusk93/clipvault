import Foundation
import CryptoKit

/// Compose layer helpers. Notes are `ClipboardType.note` rows; edits append `compose_ops`.
enum ComposeNotes {
    static let sourceApp = "ClipVault"
    static let refScheme = "clipvault"

    struct SaveResult {
        var item: ClipboardItem
        var conflict: Bool
        var merged: Bool
        var parentHash: String?
    }

    /// Title lives as a markdown H1 plus one separator blank line.
    ///
    /// The editor body is stored as-is (including trailing blank lines) so autosave
    /// does not yank empty lines out from under the caret. Trailing blanks are
    /// trimmed by the client when the notes panel closes.
    ///
    /// A body that already starts with *this same* H1 is a client round-trip or a
    /// merge result, so the title must not be stacked twice. A leading H1 holding
    /// any other text is **body content**: the explicit title is still stored, or
    /// the title field silently loses what the user typed and the body heading
    /// takes its place (regression 2026-10-13: title `sgtt frontier upgrade` became
    /// `jiu`; see tests/compose_notes_main.swift).
    static func normalizedBody(title: String?, body: String) -> String {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let b = body.replacingOccurrences(of: "\r\n", with: "\n")
        if t.isEmpty { return b }
        if leadingHeading(b) == t { return b }
        // 首行就是标题本身（历史数据/由 plain 恢复的笔记不带 "#"）：
        // 再前置一行 "# t" 会造出"重复标题"（2026-12-09 事故）。
        // 约定：body 首行等于 title 时，视为标题已在正文里。
        let firstLine = b.prefix(while: { $0 != "\n" }).trimmingCharacters(in: .whitespaces)
        if firstLine == t { return b }
        if b.isEmpty { return "# \(t)" }
        return "# \(t)\n\n\(b)"
    }

    /// Text of the body's first line when that line is an ATX H1, else nil.
    /// Compared against the submitted title instead of trusting a "# " prefix:
    /// `# Tree` is not the heading for title `T`.
    static func leadingHeading(_ body: String) -> String? {
        let firstLine = body.prefix(while: { $0 != "\n" })
        guard firstLine.hasPrefix("# ") else { return nil }
        return String(firstLine.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }

    /// 行首 markdown 标记计数（标题/列表/代码围栏/分隔线/引用）。
    /// 只数"行首"，避免把正文里的 `-` 或 `#` 当结构。
    static func markdownMarkerLines(_ text: String) -> Int {
        var n = 0
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.drop(while: { $0 == " " || $0 == "\t" })
            if line.hasPrefix("# ") || line.hasPrefix("## ") || line.hasPrefix("### ") {
                n += 1
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
                n += 1
            } else if line.hasPrefix("```") || line.hasPrefix("~~~") {
                n += 1
            } else if line == "---" || line == "***" || line.hasPrefix("> ") {
                n += 1
            } else if let dot = line.firstIndex(of: "."), line[..<dot].allSatisfy({ $0.isNumber }),
                      line.index(after: dot) < line.endIndex, line[line.index(after: dot)] == " " {
                n += 1   // "1. xxx"
            }
        }
        return n
    }

    /// 写入门禁：把 **plain 投影** 当 markdown 传会静默抹掉全部结构
    /// （2026-12-09 事故：192 个 block 被压成纯文本，标题还被截断成 36 字）。
    ///
    /// `incoming` 是**归一化前**的原始 body：归一化会给它前置一行 `# {title}`，
    /// 所以"只剩 1 行标记"仍然等于"除了标题没有任何结构"。
    /// 判定：现有笔记 ≥5 行标记，而新正文 ≤1 行标记且 ≥500 字。
    static func looksLikePlainOverMarkdown(current: String, incoming: String) -> Bool {
        guard incoming.count >= 500 else { return false }
        return markdownMarkerLines(current) >= 5 && markdownMarkerLines(incoming) <= 1
    }

    static func contentHash(id: UUID, body: String) -> String {
        let seed = "compose\n\(id.uuidString.lowercased())\n\(body)"
        return SHA256.hash(data: Data(seed.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func refURL(from raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let uuid = UUID(uuidString: raw) else { return nil }
        return URL(string: "\(refScheme)://item/\(uuid.uuidString)")
    }

    static func refId(from url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == refScheme else { return nil }
        let last = url.path.split(separator: "/").last.map(String.init) ?? url.host
        guard let last, UUID(uuidString: last) != nil else { return nil }
        return last
    }

    static func blobKeys(in markdown: String) -> [String] {
        let pattern = #"/api/(?:image|archive/asset)\?sha=([0-9a-f]{64})"#
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        let ns = markdown as NSString
        let range = NSRange(location: 0, length: ns.length)
        var seen = Set<String>()
        var out: [String] = []
        re.enumerateMatches(in: markdown, options: [], range: range) { m, _, _ in
            guard let m, m.numberOfRanges >= 2 else { return }
            let sha = ns.substring(with: m.range(at: 1)).lowercased()
            guard ArchiveImageInliner.isAssetSHA(sha), !seen.contains(sha) else { return }
            seen.insert(sha)
            out.append(sha)
        }
        return out
    }
}
