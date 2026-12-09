#!/bin/bash
# Pre-deploy / CI gate for ClipVault web + Swift snippets.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
SRC="$ROOT/Sources/ClipVault"
# gates: tests/notes-delete.test.mjs tests/note-warmth.test.mjs tests/daily-capture.test.mjs tests/frontend-smoke.test.mjs tests/wall-boot.test.mjs tests/ui-track.test.mjs tests/notes-render.test.mjs tests/masonry.test.mjs tests/day-groups.test.mjs tests/day-rhythm.test.mjs tests/day-index.test.mjs tests/pagination.test.mjs tests/search-relevance.test.mjs tests/archive-view.test.mjs tests/archive-reader.test.mjs tests/wall-resume.test.mjs tests/wall-feedback.test.mjs tests/wall-live-update.test.mjs tests/lightbox-vt.test.mjs tests/clip-link.test.mjs tests/url-safety.test.mjs tests/sse-control.test.mjs tests/sse-election.test.mjs tests/search-judgment.test.mjs tests/notes-editor.test.mjs tests/notes-calc.test.mjs tests/notes-title.test.mjs tests/markdown-render.test.mjs tests/ui-metrics.test.mjs tests/compose.test.mjs tests/share-links.test.mjs tests/sessions-ui.test.mjs tests/session-render.test.mjs tests/session-load.test.mjs tests/metrics-panel.test.mjs tests/wall-clock.test.mjs tests/wall-integrity.test.mjs tests/wall-lifecycle.test.mjs tests/session-thread.test.mjs tests/session-mine.test.mjs tests/mine-charts.test.mjs tests/list-html-sql.test.mjs tests/metrics-sql.test.mjs tests/html-hydrate.test.mjs tests/notes-render-dom.test.mjs tests/metrics-plane.test.mjs tests/oplog-panel.test.mjs tests/backup-ostore-stats.test.mjs tests/backup-panel.test.mjs tests/ostore-sync.test.mjs + swiftc http_byte_sink_main.swift + swiftc day_index_main.swift + swiftc oplog_analytics_main.swift + swiftc single_instance_main.swift + swiftc agent_notes_main.swift + swiftc note_tags_main.swift + bash scripts/check-doc-guard.sh + cargo test http-front
# jsdom is a dev-only dep. The macos CI job is a bare runner (no `npm ci` step),
# so install it here rather than letting the jsdom-backed DOM gates report as
# skipped — a skipped gate is not a passing gate. Tests still guard the import so
# a bare `node --test` never dies on `Cannot find package 'jsdom'`.
if [ ! -d "$ROOT/node_modules/jsdom" ]; then
  if command -v npm >/dev/null 2>&1; then
    echo "[check-frontend] npm ci (web test deps: jsdom)"
    ( cd "$ROOT" && npm ci --no-audit --no-fund )
  else
    echo "WARN: npm not found; jsdom-backed DOM gates will report as skipped" >&2
  fi
fi
echo "[check-frontend] node --test tests/*.test.mjs"
node --test tests/*.test.mjs
echo "[check-frontend] swiftc x-article coverage"
swiftc -parse-as-library -O tests/x_article_main.swift "$SRC/Archive/XArticleHTML.swift" -o /tmp/clipvault-x-article-html-test
/tmp/clipvault-x-article-html-test
echo "[check-frontend] swiftc weixin article slice"
swiftc -parse-as-library -O tests/weixin_article_main.swift "$SRC/Archive/WeixinArticleHTML.swift" -o /tmp/clipvault-weixin-article-test
/tmp/clipvault-weixin-article-test
echo "[check-frontend] swiftc compose plain guard"
swiftc -parse-as-library -O tests/compose_plain_guard_main.swift "$SRC/Store/ComposeNotes.swift" -o /tmp/clipvault-compose-plain-guard
/tmp/clipvault-compose-plain-guard
echo "[check-frontend] swiftc compose merge"
swiftc -parse-as-library -O tests/compose_merge_main.swift "$SRC/Store/ComposeMerge.swift" -o /tmp/clipvault-compose-merge-test
/tmp/clipvault-compose-merge-test
echo "[check-frontend] swiftc note edit activity"
swiftc -parse-as-library -O tests/note_edit_activity_main.swift "$SRC/Store/NoteEditActivity.swift" -o /tmp/clipvault-note-edit-activity-test
/tmp/clipvault-note-edit-activity-test
echo "[check-frontend] swiftc compose notes normalize"
swiftc -parse-as-library -O tests/compose_notes_main.swift "$SRC/Store/ComposeNotes.swift" -o /tmp/clipvault-compose-notes-test
/tmp/clipvault-compose-notes-test
echo "[check-frontend] swiftc wall clock (capture vs sync)"
swiftc -parse-as-library -O tests/wall_clock_main.swift "$SRC/Store/WallClockPolicy.swift" -o /tmp/clipvault-wall-clock-test
/tmp/clipvault-wall-clock-test
echo "[check-frontend] swiftc wall day index (capture day aggregate)"
swiftc -parse-as-library -O tests/day_index_main.swift "$SRC/Store/DayIndex.swift" -o /tmp/clipvault-day-index-test
/tmp/clipvault-day-index-test
echo "[check-frontend] swiftc ops analytics (buckets / percentiles / signal budgets)"
swiftc -parse-as-library -O tests/oplog_analytics_main.swift "$SRC/Store/OpsAnalytics.swift" "$SRC/Identity/ClipTimeFormat.swift" -o /tmp/clipvault-oplog-analytics-test
/tmp/clipvault-oplog-analytics-test
echo "[check-frontend] swiftc clipboard capture"
swiftc -parse-as-library -O tests/clipboard_capture_main.swift "$SRC/Capture/ClipboardCapturePolicy.swift" "$SRC/Store/BlobCAS.swift" -o /tmp/clipvault-clipboard-capture-test
/tmp/clipvault-clipboard-capture-test
echo "[check-frontend] swiftc blob CAS keys"
swiftc -parse-as-library -O tests/blob_cas_main.swift "$SRC/Store/BlobCAS.swift" -o /tmp/clipvault-blob-cas-test
/tmp/clipvault-blob-cas-test
echo "[check-frontend] swiftc origin byte sink (fd/kevent lifetime)"
swiftc -parse-as-library -O tests/http_byte_sink_main.swift "$SRC/HTTP/HTTPByteSink.swift" -o /tmp/clipvault-http-byte-sink-test
/tmp/clipvault-http-byte-sink-test
echo "[check-frontend] swiftc single-instance lock (one owner per data home)"
swiftc -parse-as-library -O tests/single_instance_main.swift "$SRC/App/SingleInstanceLock.swift" -o /tmp/clipvault-single-instance-test
/tmp/clipvault-single-instance-test
echo "[check-frontend] swiftc agent notes gate (switch/token/attribution)"
swiftc -parse-as-library -O tests/agent_notes_main.swift "$SRC/HTTP/AgentNotesAccess.swift" -o /tmp/clipvault-agent-notes-test
/tmp/clipvault-agent-notes-test
echo "[check-frontend] swiftc note tags (server-side extraction)"
swiftc -parse-as-library -O tests/note_tags_main.swift "$SRC/Store/NoteTags.swift" -o /tmp/clipvault-note-tags-test
/tmp/clipvault-note-tags-test
echo "[check-frontend] doc guard (flowkit validate_docs)"
bash "$ROOT/scripts/check-doc-guard.sh"
echo "[check-frontend] cargo test clipvault-http (bind retry)"
if command -v cargo >/dev/null 2>&1; then
  ( cd "$ROOT/http-front" && cargo test --quiet )
else
  echo "WARN: cargo not found; skipping clipvault-http gate" >&2
fi
echo "[check-frontend] python session mine"
python3 tests/session_mine_main.py
echo "[check-frontend] python session metrics"
python3 tests/session_metrics_main.py
echo "[check-frontend] vite session-app (types + tests + build)"
export PATH="$HOME/.local/node/bin:$PATH"
if command -v npm >/dev/null 2>&1; then
  ( cd "$ROOT/web/session-app" && npm ci --no-audit --no-fund >/dev/null && npm run check && npm test && npm run build )
else
  echo "WARN: npm not found; skipping session-app gate" >&2
fi
echo "[check-frontend] OK"
