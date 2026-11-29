# personal-lm — ClipVault 个人小模型

为 ClipVault 训练/部署**个人专属小模型**（27M 参数 decoder-only GPT），
支撑两个产品功能：

1. **打字自动补全** — 笔记编辑器 ghost text（防抖 260ms，Tab 接受）
2. **个人风格生成** — `⌘⇧G` 按主题生成个人文风初稿

设计稿：`../docs/designs/feature-personal-lm.md`
隐私铁律：`PRIVACY.md` —— **语料/模型产物绝不入 git、绝不上传公共 Hub**。

## 一次迭代闭环（内容增长 → 模型跟进）

```sh
cd personal-lm
./iterate.sh            # 增量导出 → 续训(warm start) → eval → bundle → 热加载
./iterate.sh --full     # 全量重建从头训
```

产物链：`corpus/`（私有）→ `checkpoints/ckpt_latest.pt` → `exports/<version>/` →
`~/Library/Application Support/Keepsake/models/personal-lm/`（cv-lm 从这里加载）。

## 双引擎路由（v2）

| 端点 | 默认引擎 | 语义 |
| --- | --- | --- |
| `POST /complete` | 本地 27M（candle/Metal，贪心+样板跳过） | ghost text：跳过 `---`/时间戳样板，直接给内容行；确定性，18ms/token |
| `POST /compose` | **Qwen3-0.6B LoRA**（`CVLM_BACKEND_URL`，mlx_lm.server :8790） | 聪明引擎出初稿；后端不可达自动回落本地小模型 |

补全评测准绳（`eval/autocomplete.py`，21 条 held-out）：
v3000 基线 exact **0%** → v8000 **66.7%**（match4 4.8%→71.4%，lcp 1.2%→66.1%）。
ppl 72.2 → 19.9。解码经验：rep_penalty 会破坏贪心的时间戳结构；多轮续写必须纯贪心；
ghost text = 结构样板跳过（`---`/时间戳/截断碎片）+ 内容行。

LoRA：`lora/prep_data.py`（加权语料 → JSONL）→ `mlx_lm lora --train --model Qwen/Qwen3-0.6B
--data lora/data --adapter-path lora/adapters --iters 3000 --num-layers 16 --batch-size 2`。
适配后的模型同属个人私有，绝不推送公共 Hub。

## 跨机同步（mac-work 使用同一模型）

训练机（mac-home）push，消费机（mac-work）pull，经 ostore 私有 S3 中继
（`clipvault/models/personal-lm/` 前缀；OSTORE_TOKEN 只在 cc 上读取，永不落 mac）：

```sh
# mac-home（训练完成后）
personal-lm/sync_model.sh push

# mac-work（拉取 + 安装，cv-lm 二进制已在 bundle 内）
git clone git@github.com:DavidMusk93/clipvault.git   # 或已有仓库 git pull
cd clipvault/personal-lm && ./sync_model.sh pull
# 首次装 LaunchAgent（替换 <user> 后）：
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.davidmusk.clipvault-lm.plist
# 之后每次更新：./sync_model.sh pull（热加载，无需重启）
```

传输验证：sha256 双端比对 + 远端对象大小校验。模型训练只在 mac-home 做，
mac-work 只消费 bundle（不训练、不导语料）。

## 服务与 applet 接入

```sh
# LaunchAgent（推荐，开机自启）
cp LaunchAgents/com.davidmusk.clipvault-lm.plist ~/Library/LaunchAgents/  # 先替换 <user>
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.davidmusk.clipvault-lm.plist

# 或手动
~/Library/Application\ Support/Keepsake/bin/cv-lm serve   # 127.0.0.1:8788
```

API（仅绑定本机，CORS 已放行 ClipVault UI）：

| 路由 | 说明 |
| --- | --- |
| `GET /health` | `{status, version}` |
| `POST /complete` `{"prefix": "...", "max_tokens": 24}` | 补全（贪心，遇行止） |
| `POST /compose` `{"prompt": "...", "max_tokens": 256, "temperature": 0.8}` | 风格续写 |

CLI：`cv-lm complete "prefix" [--max-tokens 24] [--no-stop]`

其他 applet 两种接法：
1. **HTTP**：`curl 127.0.0.1:8788/complete ...`（零依赖）
2. **库**：`cvlm-core = { path = "../clipvault/personal-lm/rust/cvlm-core" }`
   ```rust
   let eng = cvlm_core::Engine::load(&bundle_dir)?;
   let text = eng.generate(prefix, &GenParams { max_tokens: 24, ..Default::default() })?;
   ```

## 技术栈与训练事实

| 项 | 值 |
| --- | --- |
| 语料 | clipflow.db（text/note/compose/OCR/批注）+ nmem 全部 memories ≈ **21.8M 字符** |
| Tokenizer | 从零 byte-level BPE，vocab 16384，中文 ≈1.4 字/token（pair-index + lazy heap，7 秒训完） |
| 模型 | GPT-2 风格：8 层 · d=384 · 6 heads · ctx 512 · **27M 参数** |
| 训练 | MPS (M1 Pro)，fp32，~13.5k tok/s，3000 步 ≈ 49M tokens ≈ 5 epochs，~65 分钟 |
| 推理 | Rust + candle 0.11 (Metal)，**与 PyTorch 前向数值验证一致** |
| 部署 | cv-lm serve（独立进程，manifest mtime 热加载） |
| 环境管理 | uv + `.venv`（CPython 3.12 + torch 2.15 + regex + safetensors） |

## 目录

```
personal-lm/
  data/          export_clipflow.py · export_nmem.py · build_corpus.py · common.py(secret 过滤)
  train/         tokenizer.py · model.py · train.py · export_bundle.py
  eval/          perplexity.py
  rust/          cvlm-core(库) + cv-lm(bin)  ← cargo build --release
  scripts/       patch_mlx_server.py(mlx_lm 补丁) · cv-lm-watchdog.sh(后端守护)
  iterate.sh     一键增量迭代
  PRIVACY.md     隐私铁律（必读）
  corpus/ exports/ checkpoints/ .venv/   ← 全部 gitignored，私有
```

## 运行期守护（ghost 后端）

两个已知运行期坑，换机/升级 mlx_lm 后都要复查：

**1. mlx_lm 的 exact-cache-hit 会杀死生成线程**（HTTP 仍活着，launchd 救不了）

零 token 生成（立即 EOS / 命中 stop / 客户端中断）会把「prompt 本身」写进
prompt cache；同一 prefix 再请求即 exact hit → `rest == []` → 段被 pop 空 →
`ValueError: Sequence N has an empty prompt` → 生成线程永久退出，之后所有请求
404 `generation thread died`。ghost 停顿重发正好天天触发。

```bash
.venv/bin/python scripts/patch_mlx_server.py --check   # 是否已打
.venv/bin/python scripts/patch_mlx_server.py           # 打补丁（幂等）
.venv/bin/python scripts/patch_mlx_server.py --revert  # 还原
```
升级 mlx_lm 后补丁丢失 → 重跑一次；`--check` 适合放进启动脚本。

**2. 看门狗**：每 5 分钟发一个 1-token 探针，非 200 或含 `died` 即
`launchctl kickstart -k`（健康时静默，日志 `~/Library/Logs/cv-lm-watchdog.log`）。

```bash
cp scripts/cv-lm-watchdog.sh ~/bin/ && chmod +x ~/bin/cv-lm-watchdog.sh
# LaunchAgent: com.davidmusk.cv-lm-watchdog · StartInterval 300 · RunAtLoad
```

**3. 部署新鲜度**：`cv-lm` 的 `version` 字段是 bundle 版本，**不代表代码版本**。
核对源码特性是否真编进二进制：`strings "$KEEPSAKE_HOME/bin/cv-lm" | grep 'line-hit'`。

