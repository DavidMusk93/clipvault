# 笔记写入加固（2026-12-09 事故复盘与门禁）

> 触发事件：一篇 16KB 笔记"保存异常"→ 手工恢复时把 plain 当 markdown 整篇覆盖 →
> 192 个 block 摊成纯文本、标题被截成 36 字。本文记录原因与五道门禁。

## 1. 事故链（两层，互相放大）

```text
 层一 数据：notebase 里一条 update 与快照状态不兼容（容器 v0，未压缩，125B）
        │  engine: crdt: text diff retains 49 items but state only has 0
        ▼
    NotebaseShadow.writePrimary → false → ComposeError.engine
        │  "笔记引擎写入失败，本次保存已取消（旧内容仍在）"（每 30s 重试，每次 ~600ms）
        ▼
    这篇笔记永远存不上（其它笔记正常）—— 没有坏 update 隔离，也没有自愈

 层二 操作（我）：用 notes.plain（无 markdown 标记）当 body 做 merge=false 整篇覆盖
        │  ComposeNotes.normalizedBody：body 不以 "# title" 开头 → 前置 "# title"
        │  web noteTitleText：找不到 "# " 行 → noteExcerpt(text).slice(0,36)
        ▼
    36 字标题 + 正文里重复一行标题 + 结构标记全丢 → 用户看到"完全错乱"
```

## 2. 五道门禁（已上线，逐条 commit）

| # | 门禁 | 位置 | 行为 |
| --- | --- | --- | --- |
| 1 | **plain 覆盖 markdown 门禁** | `ComposeNotes.markdownMarkerLines / looksLikePlainOverMarkdown` + `saveComposeNoteLocked` | 现有 ≥5 行标记、新正文 ≤1 行标记且 ≥500 字 → 拒绝；`/api/notes` 409 `markdown_expected`；请求带 `force:true` 才允许降级 |
| 2 | **引擎写入自愈** | `NotebaseShadow.writePrimaryRepairing` | 写失败 → delete 引擎侧该篇 → 用同一份 markdown 重新 import → load 读回校验；成功打 `[notebase] repaired note …` |
| 3 | **历史查询 + 受支持的还原** | `GET /api/notes/{id}/history`、`scripts/restore_note.py`（`scripts/cv-note-restore`） | 列最近 50 个快照（seq/ts/bytes）；`--seq N --dry-run` 预览、`--seq N` 还原（CAS + force），写后逐字校验 |
| 4 | **重复标题消除** | `ComposeNotes.normalizedBody` + `web saveNoteNow` | body 首行 == title 时不再前置 `# title`；前端不再回写"从首行截断出来的标题" |
| 5 | **每小时只读体检** | `GET /api/notes/_audit` + LaunchAgent `com.davidmusk.clipvault-notebase-check` | 逐篇 `vault.load + markdown()`，返回 `{notes, loaded, failed[], ms}`；有失败退出码 1，落 `Keepsake/logs/notebase-check.out.log` |

```text
 写入门禁（分层，谁都不能悄悄抹结构）
 ┌ 用户路径 merge=true ──────────────► 原样（语义不变，保留自由编辑）
 ├ agent merge=false ── plain 投影 ──► 409 markdown_expected（除非 force:true）
 └ 引擎写失败 ───────── 坏 update ───► 自愈：重建该篇状态，保存继续 + 日志
                                        └ 自愈也失败 → 仍然 fail closed
```

## 3. 运维手册（下次直接照做）

1. **单篇存不上**：先看 `ui_metrics.note_save.ok` 与 `clipvault.err.log` 的 `crdt: Decode error`；
   再 `curl /api/notes/_audit` 定位坏篇；写入时自愈已兜底。
2. **要从历史恢复**：`scripts/cv-note-restore --note <id> --list` → `--seq N --dry-run` → `--seq N`。
3. **不要用 plain 回写**：API 的 `body` 是 markdown；`notes.plain` 只是投影。
4. **改 launchd 任务**：launchd 没有 Full Disk Access，命令要内联，别指向 `~/Documents` 脚本。
5. **诊断写操作**：先 `sqlite3 .backup`，写后必须校验（markdown 标记数 / block kinds / 标题长度 / 无冲突标记）。

## 4. 验证记录（2026-12-09）

- 门禁：plain 713 字 → `409 markdown_expected`；`force:true` → 200。
- 自愈：人为投毒一条不兼容 update → 保存 200 `ok:true`，日志 `repaired note …`。
- 还原：建 A → 改 B → `--seq 0` → 内容回到 A，逐字校验一致。
- 体检：`/api/notes/_audit` → `{ok:true, notes:440, loaded:440, failed:[], ms:2775}`；launchd 每小时跑，本次退出码 0。
- 解析：`decode_blob` 支持容器 v0（未压缩 loro）与 v1（zstd）。

## 5. 诚实边界

- 门禁只挡 `merge=false`（agent）路径；用户在编辑器里的自由编辑不受限。
- 自愈会**丢弃该篇引擎侧历史**（重建 doc），正文以本次 markdown 为准。
- 体检只验证"能加载"，不验证"内容等于 plain 投影"；后者需要离线工具
  `personal-lm/data/check_notebase.py`（带 loro 解码，可在终端跑）。
