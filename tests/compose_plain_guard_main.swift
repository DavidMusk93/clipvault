import Foundation

// Stubs: ComposeNotes.swift 依赖的两个外部类型（与 tests/compose_notes_main.swift 一致）
struct ClipboardItem {}
enum ArchiveImageInliner {
    static func isAssetSHA(_ sha: String) -> Bool { true }
}

// 单测：plain-over-markdown 写入门禁（2026-12-09 事故）
// 规则：现有笔记有 ≥5 行 markdown 标记，而新正文 ≥500 字且 0 标记 → 拒绝。
// 覆盖：plain 投影必须拦；正常 markdown 放行；短正文/无结构笔记不误伤。

@main
enum ComposePlainGuardTests {
    static func main() {
        var fails = 0
        func ok(_ name: String, _ cond: Bool) {
            if cond { print("OK \(name)") }
            else {
                FileHandle.standardError.write(Data("FAIL \(name)\n".utf8))
                fails += 1
            }
        }
        let structured = """
        # index design for high cardinality column

        我是数据库开发人员。要为 parquet 的高基数列设计模糊 row-id 索引。

        ## 场景

        - parquet append-only 写入
        - rg 一般长度限制 1024*1024

        ## 语义

        - 模糊 = 不存原始值，只存 hash
        - row-id 在 row group 层面

        ```
        magic 4b // FIDX
        ```
        """

        // 1) plain 投影（无任何行首标记）→ 必须拦
        let plainBody = """
        index design for high cardinality column
        我是数据库开发人员。要为 parquet 的高基数列设计模糊 row-id 索引。
        场景
        parquet append-only 写入
        rg 一般长度限制 1024*1024
        语义
        模糊 = 不存原始值，只存 hash
        row-id 在 row group 层面
        索引是独立的文件，不扩展 parquet 的 format
        设计决议
        为什么是模糊+row-id
        bloom filter 对于高基数列基数越高过滤效果越好
        准确的 key 索引可以定位到行
        保存原来的 key 为了优化查询离不开排序构建开销大
        拒绝什么
        一个 rg 中如果 key 的占比超过 3/100 则拒绝采集 row-id
        组合 filter 时 and 的 row-id 集合占比超过 1/1000 拒绝使用该索引
        实现
        index 的使用代价几乎都是 page cache 的加载
        约束
        我们不存 key 原始值对 key 预处理后执行 hash 取模
        rg_size 小于 1024 就放弃索引
        """
        // 真实事故里的正文是 16k 字：门禁只在"足够长"时才判定（>=500），这里补足长度
        let plain = plainBody + "\n" + plainBody + "\n" + plainBody
        ok("plain-rejected", ComposeNotes.looksLikePlainOverMarkdown(current: structured, incoming: plain))

        // 2) 正规 markdown（保留结构）→ 放行
        ok("markdown-allowed", !ComposeNotes.looksLikePlainOverMarkdown(current: structured, incoming: structured))

        // 3) 短正文 → 不误伤（用户可能整篇删掉只留一句）
        ok("short-text-allowed", !ComposeNotes.looksLikePlainOverMarkdown(current: structured, incoming: "只有一句话。"))

        // 4) 现有笔记本来就没结构 → 不误伤
        ok("structureless-allowed", !ComposeNotes.looksLikePlainOverMarkdown(current: plain, incoming: plain))

        // 5) 只剩 1 行标记（等于没有结构）→ 仍然拦；保留 ≥2 行结构 → 放行
        let oneMarker = plain + "\n\n- 仍然保留一条列表"
        ok("one-marker-rejected", ComposeNotes.looksLikePlainOverMarkdown(current: structured, incoming: oneMarker))
        let twoMarkers = plain + "\n\n- 列表一\n- 列表二"
        ok("two-markers-allowed", !ComposeNotes.looksLikePlainOverMarkdown(current: structured, incoming: twoMarkers))
        let threeMarkers = plain + "\n\n- 列表一\n- 列表二\n- 列表三"
        ok("three-markers-allowed", !ComposeNotes.looksLikePlainOverMarkdown(current: structured, incoming: threeMarkers))

        // 6) 只带标题行（归一化会前置 "# title"）仍然算 plain → 必须拦
        ok("title-only-rejected",
           ComposeNotes.looksLikePlainOverMarkdown(current: structured, incoming: "# 标题\n\n" + plain))
        // 7) 标记计数：行首才算
        ok("marker-count", ComposeNotes.markdownMarkerLines(structured) >= 5)
        ok("marker-count-zero", ComposeNotes.markdownMarkerLines(plain) == 0)
        ok("marker-count-numbered", ComposeNotes.markdownMarkerLines("1. a\n2. b\nplain # not a heading") == 2)

        if fails > 0 { exit(1) }
        print("compose plain guard: all OK")
    }
}
