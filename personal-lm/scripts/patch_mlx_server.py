#!/usr/bin/env python3
"""patch_mlx_server.py — 修 mlx_lm.server 的「空 prompt 杀死生成线程」缺陷。

## 缺陷（2026-11-29 定位，mlx_lm 0.28+ 均存在）

`server.py` 里 prompt cache 命中后这样算要处理的段：

    cache, rest = self.prompt_cache.fetch_nearest_cache(current_model_key, prompt)
    prompt_cache_count = len(prompt) - len(rest)
    N = prompt_cache_count
    while N > 0:
        if N >= len(segments[0]):
            N -= len(segments.pop(0))       # <- rest 为空时把 segments 全 pop 光
            segment_types.pop(0)
        else:
            segments[0] = segments[0][N:]
            break
    ...
    batch_generator.insert_segments(segments=[segments], ...)

当 `rest == []`（即 **exact cache hit**）时 `segments` 变成空列表，
`insert_segments` 里 `seq = [s for s in seq if s]` → `[]` → 抛
`ValueError: Sequence N has an empty prompt.`。

该异常发生在 `_run_generate` 主循环外层，**生成线程直接退出且不重建**；
此后每个请求都 404 + `RuntimeError: generation thread died`，直到进程重启。
HTTP 线程活着，所以 launchd KeepAlive 不会（也无法）救。

## 什么时候会拿到 exact hit

`insert_cache` 写入的是 `r.all_tokens`（prompt + 生成 token）。若某次生成
**0 个 token**（立刻 EOS / 立即命中 stop 序列 / 客户端中断），缓存键就等于
prompt 本身 → 下一个**相同 prompt**（ghost 用户在原地停顿、编辑器重发同一
前缀）就是 exact hit → 崩。

## 修法

exact hit 时把最后一个 token 留在缓存外（与 `longer` 分支里
`prefix = min(len(tokens) - 1, result.common_prefix)` 的既有做法一致），
保证 `insert_segments` 永远有非空段；缓存不可裁剪则弃用缓存重算整段。

用法:
    python3 scripts/patch_mlx_server.py            # 打补丁（幂等）
    python3 scripts/patch_mlx_server.py --check    # 只检查是否已打
    python3 scripts/patch_mlx_server.py --revert   # 还原
"""
import argparse
import importlib.util
import sys
from pathlib import Path

MARKER = "# [cvlm-patch] keep the last token out of an exact cache hit"

OLD = """                    cache, rest = self.prompt_cache.fetch_nearest_cache(
                        current_model_key, prompt
                    )
                    prompt_cache_count = len(prompt) - len(rest)
"""

NEW = """                    cache, rest = self.prompt_cache.fetch_nearest_cache(
                        current_model_key, prompt
                    )
""" + MARKER + """
                    # An exact cache hit returns rest == [] and the segment
                    # loop below pops every segment, so insert_segments raises
                    # "Sequence N has an empty prompt" and the generation
                    # thread dies for good. Leave one token outside the cache
                    # (same trick as the `longer` branch above).
                    if not rest and prompt:
                        if cache is not None and can_trim_prompt_cache(cache):
                            trim_prompt_cache(cache, 1)
                            rest = prompt[-1:]
                        else:
                            cache, rest = None, prompt
                    prompt_cache_count = len(prompt) - len(rest)
"""


def server_path() -> Path:
    spec = importlib.util.find_spec("mlx_lm.server")
    if spec is None or not spec.origin:
        sys.exit("mlx_lm.server not found in this interpreter")
    return Path(spec.origin)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--revert", action="store_true")
    args = ap.parse_args()

    p = server_path()
    src = p.read_text()
    patched = MARKER in src

    if args.check:
        print(f"{p}: {'PATCHED' if patched else 'NOT patched'}")
        return

    if args.revert:
        if not patched:
            print("already unpatched")
            return
        p.write_text(src.replace(NEW, OLD))
        print(f"reverted {p}")
        return

    if patched:
        print(f"already patched: {p}")
        return
    if OLD not in src:
        sys.exit(f"anchor not found in {p} — mlx_lm layout changed, fix OLD in this script")
    p.write_text(src.replace(OLD, NEW, 1))
    print(f"patched {p}")


if __name__ == "__main__":
    main()
