# feature-personal-lm v5 — 重训战役设计（数据 × T³ × 基座/推理框架 × 交互）

> 状态：设计稿（2026-12-08，mac-work M5 Pro 48GB）
> 前作：`feature-personal-lm.md`（v1，2026-11-21）、goalx `clipvault-personal-lm-applet`（已关）
> 本文只写**可复现的事实与门禁**；没有证据的猜测标 `[待测]`。

## 一句话结论

v4 之前的问题是**数据源窄 + 评测自欺 + 小模型在随机切分上过拟合**：98M 模型 val_loss
0.1416、autocomplete exact 89.2% 全是"见过这句"的记忆效应；note/session/编辑历史
（用户真正的写作面）**根本没进语料**。v5 做四件事：①补齐笔记/会话/编辑历史三类真源；
②用 T³（Training-Time Testing）把"多 epoch 记忆"改成"跨半批泛化"；③把 compose 引擎
从 1.7B Qwen 换成 Inkling 2 Mini（26.4B/5.4B active，Apache-2.0，17.3GB 4bit，能在 48GB
Mac 上跑）；④把模型运行状态与反馈闭环做进 note 输入面。

## 现状与诊断（2026-12-08 实测）

| 项 | 实测值 | 含义 |
| --- | --- | --- |
| ghost 引擎 | `cv-lm :8788` 本地 98M（12L/768d/12h/**ctx512**/vocab16384），bundle `v20000-e1795423650` | 12-08 在线 |
| ghost 快引擎 | `cv-lm-mlx :8787`（MLX 自定义），p50 60ms | 12-08 在线 |
| compose 引擎 | `mlx_lm server :8790` → **Qwen3-1.7B v3**（`qwen3-1.7b-personal-mlx-v3`） | v4 权重未在本机 |
| 训练语料 | `corpus/all_weighted.txt` 195MB（11-27 版），156k docs | 停更 11 天 |
| quantized 语料源 | nmem 15.1M chars / repos 42.2M / lark 22.7M / clipflow 3.2M | 旧快照 |
| 评测 | `eval/autocomplete.py` 从 compose 最新版取 gold | 训练集内 → 记忆效应 |
| val_loss | 0.1416（20000 步） | 随机切分 + 同文档 → 过拟合，不是"学会" |

### 缺口（本次要补的）

```text
真实写作面（用户的手）            v4 语料里有吗？       v5 处理
─────────────────────────────────────────────────────────────
notebase.db  notes.plain           ✗ 完全没有            新 exporter
notebase.db  Loro 版本历史          ✗ 完全没有            版本对 → 纠错/改写样本
PG session  prompt/assistant       ✗ 完全没有            新 exporter（长对话优先）
nmem 增量                          △ 停在 11-24（3902）  重导（5248）
repos 增量（fleet-ops/flowkit/recallfs） △ 停在 11-27      增量
clipflow compose/OCR                ✓ 但只有最新版        保留
lark 聊天                           ✓ 停在 11-25          增量
```

## 1. 数据面 v5

### 1.1 真源 → 语料（ASCII）

```text
 ~/Library/Application Support/Keepsake/
 ┌──────────────────────┐   plain + Loro blobs (zstd, "IKS1\x01" 头)
 │ notebase.db          │──────────────────────────────┐
 │  notes 438 / 376KB   │                              │  export_notes.py (NEW)
 │  snapshots 619       │   619 版 → (v_i → v_j) 对     │   · 整篇 = 正文语料
 │  updates 5238 / 9MB  │──────────────────────────────┤   · 版本对 = 纠错/改写样本
 └──────────────────────┘                              │
 ┌──────────────────────┐                              │
 │ clipflow.db          │  items/compose/OCR/批注      ├──► export_clipflow.py (改)
 │  9,490 items/2.45MB  │                              │
 └──────────────────────┘                              │
 ┌──────────────────────┐  hook_events(prompt,asst)    │
 │ PG d2 (via :55432)   │  2,986 prompts/2.16MB asst   ├──► export_sessions.py (NEW)
 │  1.44M events        │  679 sessions / 20 长会话    │
 └──────────────────────┘                              │
 ┌──────────────────────┐                              │
 │ d2 store.sqlite3     │  5,248 memories / 18.76M     ├──► export_nmem_v2.py (重跑)
 │  (scp 快照, immutable)│                              │
 └──────────────────────┘                              │
 ~/Documents/01_Projects/{flowkit,fleet-ops},recallfs   ├──► export_repos.py (增量)
 ~/.lark (lark-cli)                                     ├──► export_lark.py (增量)
 arxiv/papers 本地库                                     └──► 既有
                                                               │
                                                               ▼
                    ┌──────────────────────────────────────────────────┐
                    │ clean_text（行级 secret 过滤，common.py 铁律）    │
                    │ dedup(sha1) → 时间切分 → 加权 → <|doc|> 流        │
                    └──────────────────────────────────────────────────┘
                        │                                   │
                  train (≤ 2026-11-30)              valid (2026-12-01..08)
                        │                                   │
                        ▼                                   ▼
                 corpus/all_weighted.txt              evals/holdout.jsonl
```

### 1.2 权重（v5 拟定，可调但要有 eval 证据）

| 组 | 权重 | 理由 |
| --- | --- | --- |
| notes（正文/版本对） | ×5 | 用户手写、目标分布最接近 |
| session prompt（用户提问） | ×4 | 用户真实表达 + 意图 |
| session assistant | ×1 | 别人的字，只学结构与术语 |
| nmem | ×3 | 用户精炼过的判断/设计 |
| compose 最新版 | ×4 | 打字面 |
| repos 文档 | ×2 | 领域词汇/设计密度高 |
| lark | ×1.5 | 高频真实口语，噪声多 |
| OCR / 复制文本 | ×0.5–1 | 噪声 |
| arxiv/papers | ×1 | 英文骨架，防中文口语坍缩 |

### 1.3 编辑历史怎么变成训练信号

```text
Loro snapshot v_i  ──┐
                     ├──► 句子级 diff ──► 三类样本
Loro snapshot v_j  ──┘        │
                              ├─ 续写: (v_i 前缀) → v_j 新增文本
                              ├─ 纠错: (输出对) 错→对，只保留编辑距离 1..12 的对
                              └─ 重写: 同级整段替换（风格重述）
```

边界：Loro blob 是 `"IKS1\x01" + zstd(loro snapshot)`，本机已用 `loro==1.19.0`
验证可解（8.5MB snapshot → 41MB doc → `blocks[].meta.text`）。secret 过滤在 doc 级做。

## 2. 训练面 v5：T³（Training-Time Testing）

### 2.1 为什么是它

我们的处境正是论文的"data-constrained pretraining"：语料 ~1.5 亿 token，模型 30–100M，
必然多次遍历同一批 token。第 10 个 epoch 时 loss 下降已经不代表"学到"，只代表"更贴这几条
token"。T³ 用一个 batch 内部的支持集/查询集把这一点拆开：

```text
 每个 step:
   batch ──► 切两半
              ┌──────────── A（支持集）────────────┐
              │ g_A = ∇L_A(θ)                      │
              │ u   = unit(g_A[MLP])               │
              │ φ   = θ − η·u        η = 0.3       │  ← 只移动 MLP 矩阵
              └────────────────┬───────────────────┘
                               │ 在 φ 上算第二半的梯度
              ┌────────────────▼───────────────────┐
              │ g_Q = ∇L_Q(φ)   （不回传 shift）    │
              │ 还原 θ                              │
              └────────────────┬───────────────────┘
                               ▼
                 opt.step( (g_A + g_Q) / 2 )      ← 其余配方不变

 直观: 一步只在 A 上走，然后在 Q 上验收；验收梯度把更新拉向
       "对 A 有用、也对 Q 有用"的方向 → 跨半批泛化，而不是记住这批。
```

论文给的数（同配方只加 T³）：300M/16 遍 −0.0144、600M/8 遍 −0.0122、1.4B/8 遍 −0.0151
nats/token；step 时间 +6~9%；单遍训练**无收益**（我们不是单遍，所以适用）。
关键消融：把 Q 换成"自己那半"（self-test）在第 5 个 epoch 后反而比基线差 → 收益来自
**没见过的半批**，不是 lookahead。

### 2.2 本地落地（不改配方，只加三行语义）

| 参数 | 值 | 说明 |
| --- | --- | --- |
| 掩码 P | 所有 MLP 权重（`fc`/`mlpproj`） | 论文 1h 档用 Muon 更新的全部矩阵，15min 档用 MLP |
| η | 0.3（可调度到 0.5） | 归一化步长，与梯度大小无关 |
| 近似 | first-order（省掉 ∂φ/∂θ） | 精确版 3.5× 时间，8 遍以上两者差 <0.004 |
| 混合 | (g_A + g_Q)/2，**保留 A 的梯度** | 纯 FOMAML（只用 g_Q）比基线差 0.021 |
| 额外成本 | 一次归一化 + 两次原地加减 | MPS 上实测 step 时间 `[待测]` |

### 2.3 其它改动（与 T³ 独立，但必须一起做才有意义）

- **ctx 512 → 1024**：笔记动辄 15k 字，512 只能看到碎片。
- **时间切分验证集**：valid 只收 12-01 之后的文档，杜绝同文档泄漏。
- **tokenizer v2**：vocab 32k（现 16k 中文 1.4 字/token 太贵）；加 `<|fim_*|>` 与
  `<|edit|>` 特殊 token，给纠错/改写任务留位置。
- **去重**：sha1 文档级 + 行级 n-gram（repos 与 lark 重复率高）。
- **规模**：先 98M（12L/768d/12h）跑通 T³，再决定是否上 160M（16L/896d）。

## 3. 基座与推理框架选型

### 3.1 Inkling 2 Mini 事实（2026-12-08 核实）

| 项 | 值 | 来源 |
| --- | --- | --- |
| 参数 | 26.4B total / 5.4B active（3.4B 单遍 + 每次 loop ≈1.0B，共 3 遍） | 官方 model card |
| 架构 | 24 层 decoder-only + MoE（128 专家取 8）+ 中间 12 层循环 3 次；混合 local/global attention | 同上 |
| 权重 | Apache 2.0；`thinkingmachines/Inkling-2-Mini`（HF 368k downloads） | HF API |
| 尺寸 | 官方 ~20GB（NVFP4/MXFP8）；MLX 4bit 17.30GB；GGUF Q4_K_M 16.61GB | HF tree |
| 上下文 | 1M tokens；原生多模态（text+image） | model card |
| 硬件 | 官方列 "Apple silicon 32GB+"；Ollama / Exo / llama.cpp GGUF / MLX 均有产物 | model card + HF |
| 发布日期 | 2026-11-20 | model card |

判断：**compose/长文/技术方案用它，ghost 不用它**。ghost 要 50ms 级首字，5.4B active
在 M5 Pro 上不可能；它适合"停下来想一段"的场景（⌘⇧G、/compose、纠错解释）。

### 3.2 路由（改造后）

```text
 击键 ──► ① 检索行召回 (0ms)           ──► ghost 候选
      ──► ② 词级补全   (0ms)           ──► ghost 候选
      ──► ③ 98M 小模型 (60ms, 只有它够快) ──► ghost 主候选（本地 MLX）
      └─ 停顿 >800ms ──► ④ Qwen3-1.7B v5 (0.2–0.9s) ──► 整行/整段建议（可选开关）

 ⌘⇧G ──► ⑤ Inkling 2 Mini 4bit (MLX, 17.3GB) ──► 个人风格初稿（带引用/检索上下文）
      └─ 不可用 ──► 回落 ④ ──► 回落 ③

 /correct ──► ⑥ 编辑对模型（v5 新增，小模型 + 词典层门禁）──► 只给候选，不自动改正文
```

### 3.3 推理框架（实测先行，别凭感觉）

| 框架 | 版本（12-08） | 定位 | 决策 |
| --- | --- | --- | --- |
| MLX / mlx-lm | mlx 0.32.5 / mlx-lm 0.32.2（本机） | Apple GPU 原生，单机最快小模型 | **ghost 与 Inkling 首选**（mlx-community 已有 4bit/oQ4e） |
| llama.cpp | v1.1.1 | GGUF 通用，Inkling 有 unsloth GGUF | 备选；只在 MLX 不支持某量化格式时用 |
| Ollama | v0.40.21（本机 0.31.1） | 易用，官方点名支持 Inkling | 只做"能跑起来"的对照组，不做生产 |
| Exo | 1.0.71 | 多机拼算力 | 单机 48GB 够用，不引入 |

门禁（G-bench）：Inkling 2 Mini 4bit 在 M5 Pro 上必须同时满足
TTFT ≤ 800ms（2k 上下文）、decode ≥ 20 tok/s、常驻 RSS ≤ 32GB，否则不切。

## 4. 评测与验收（先立准绳，再训练）

```text
 eval 套件（v5）
 ├── completion  时间切分：用 11-30 前的前缀，预测 12-01 后真实写的下一行
 │                指标：exact / match4 / lcp / 平均补全长度 / 丢弃率
 ├── correction  来自 Loro 版本对的 (错, 对)：precision / recall / 误改率（关键）
 ├── style       note 标题 → 生成 200 字：人工 5 分制 + 与真实续写的 lcp
 ├── semantic    中文完形/指代/术语一致性（40 题，人工判分）
 └── memo        probe：语料文档前半当 prompt，看逐字复现率（越低越"泛化"）

 过门禁才算数：
   语义  ≥ 4/5 题数 ≥ 28        （现基线未测，先测）
   纠错  误改率 ≤ 2% 且 recall ≥ 40%
   补全  p50 ≤ 120ms，丢弃率 ≤ 5%
   风格  人工评分 ≥ 3.5/5
```

## 5. 交互与推荐

```text
 ┌ note 编辑器 ─────────────────────────────────────────────┐
 │  正文 …                                                   │
 │  ┌──────────────── 状态条（新）─────────────────────────┐ │
 │  │ ● ghost 98M/MLX · p50 62ms · queue 0 · 热           │ │
 │  │ ○ compose Inkling-2-Mini-4bit · 已加载 17.3G/48G    │ │
 │  │ ⚠ 后端降级：8790 不可达 → 回落 v20000               │ │
 │  └──────────────────────────────────────────────────────┘ │
 │  候选行（Tab 接受 / → 下一个 / Esc 拒绝，拒绝即反馈）      │
 └───────────────────────────────────────────────────────────┘

 反馈闭环:
   接受/拒绝/接受后又改 ──► Keepsake/logs/ghost-feedback.jsonl
        │                          │
        │                          ├─ 立即：调 conf 门禁、候选排序权重
        │                          └─ 离线：构造 (accept, reject) 对 → 偏好重加权 / DPO-lite
        └─ 推荐：recency × 语义相似 × 风格匹配（同一作者行优先）
```

## 6. 交付阶段（对应 goalx frontier）

| 阶段 | 内容 | 验收 |
| --- | --- | --- |
| P0 | 基线快照（现有三引擎质量/延迟/memo） | `eval/baseline_v5.json` |
| P1 | `export_notes.py`（正文+版本+编辑对） | 文档数/字符数/manifest + secret 扫描 0 命中 |
| P2 | `export_sessions.py`（PG，长对话优先） | 同上 |
| P3 | 语料 v2（时间切分/去重/权重）+ `eval/` 四套 | 能一键生成 train/valid/evals |
| P4 | tokenizer v2 + T³ 训练器 | 小规模 sanity：T³ vs 基线 val 曲线 |
| P5 | 全量训练（98M，ctx1024，T³） | val 时间切分 perplexity 低于基线 |
| P6 | Inkling 2 Mini 4bit 推理基准 | 过 G-bench 三条 |
| P7 | 状态条 + 反馈闭环 | 编辑器可见，日志可查 |
| P8 | 推荐排序 v2 | 接受率提升（有前后对比） |

## 7. 诚实边界

- 98M 从零模型不会因为"多训"就获得中文语义能力；v5 的目标是**别把记忆当理解**，
  并把 compose 的语义能力外包给 Inkling（26B 级），不是让小模型变聪明。
- T³ 的收益是 0.012 nats/token 量级；在小数据集上可能被噪声淹没，所以必须用
  paired seeds + 时间切分验证，单次跑赢不算数。
- Inkling 2 Mini 在 M5 Pro 上的实际速度、以及本机 LoRA 是否可行，**都还没测**。
  本机微调 26B MoE 不现实（48GB 统一内存要同时放优化器状态）；真正微调走 Tinker
  或云端 GPU，本地只做推理 + 上下文/检索个性化。
- 笔记与会话含内网 IP、凭据、客户信息：全链只落本机 `corpus/` 与私有 ostore，
  绝不入 git / 公共 Hub（`PRIVACY.md` 铁律不变）。

## 8. 实施记录（2026-12-08，mac-work）

### 8.1 已落地

| 件 | 文件 | 实测 |
| --- | --- | --- |
| 笔记真源 | `personal-lm/data/export_notes.py` | 436 docs / 382,781 字符；840 版本 / 782,175；**954 编辑对**；最终文本 vs `notes.plain` 375 命中 / 2 差异 |
| 会话语料 | `personal-lm/data/export_sessions.py` | 454 会话 / 2,540,081 字符；我的提问 449 / 484,805 |
| 时间戳索引 | `personal-lm/data/build_ts_index.py` | compose 339 / note 438 / text 6,572 / ocr 1,671 / anno 23 / nmem 4,944 / repos 4,504 |
| 时间切分 | `personal-lm/data/build_corpus.py` | train 165.1M 字符 / valid **1,341 docs / 5.62M 字符**（12-01 之后） |
| 四套评测 | `personal-lm/eval/suites.py` | completion / semantic / correction / style，全走 HTTP |
| T³ 训练器 | `personal-lm/train/train.py --t3` | MLP trial step、η=0.3、first-order、保留 g_A；7.5k tok/s（ctx1024/batch8/bf16） |
| 状态端点 | `cv-lm` `GET /status` | 聚合 8787/8790 健康、`/complete` p50/p90、路由 env、bundle 版本 |
| 状态条 | `web/assets/model-status.mjs` | Shadow DOM 悬浮 pill，4s 轮询、不可见即停、失败退避 |

### 8.2 基线（同一批用例，时间切分前）

| 引擎 | completion exact | semantic hit | correction sim_gain | style lcp | p50 |
| --- | --- | --- | --- | --- | --- |
| `:8788` → Qwen3-1.7B v3 | 0.0% | — | — | — | 994ms |
| `:8787` 98M（时间切分 valid） | 5.0% | 7.5% | **−0.83** | 0.003 | 47ms |
| `:8790` Qwen（时间切分 valid） | 8.0% | **0.0%** | **−0.26** | 0.001 | 485ms |

读法：训练集内 89.2%（11-23 记录）在时间切分下变成 5–8%；`sim_gain` 为负说明两个引擎
都不会真纠错（Qwen 抄原句，98M 吐空）。这两条是 v5 要动的分母。

### 8.3 训练run（进行中）

`train.py --steps 6000 --block 1024 --batch 8 --layers 12 --d-model 768 --heads 12
--lr 2e-4 --warmup 400 --resize-pos --t3 --bf16 --ckpt-name ckpt_v5.pt`

- warm start：`models/personal-lm/model.safetensors`（110.6M 参数，12L/768d），pos_emb 512→1024 线性插值
- 数据：`corpus/tokens_v2.bin` 77.27M tokens（165.1M 字符，2.14 字符/token）
- 吞吐 7.5k tok/s → 6000 步（49M tokens）≈ 110 分钟
- 起始 val（新数据、插值后）6.89 nats/token；训练 loss 4.5 → 观察中
- 验收：T³ vs 无 T³ 的 paired 短跑 + 时间切分四套评测重跑（P5 收尾）

### 8.4 Colab 训练结果与上线（2026-12-08 22:3x）

| 项 | 值 |
| --- | --- |
| 会话 | `ptrain`（L4，4.82 CU/h） |
| 配置 | 111M、ctx1024、batch16、**T³ η=0.3**、20000 步 = 327M tokens（≈4.2 epoch） |
| 吞吐 | 36.5k tok/s（v4 无 T³ 41.5k → T³ 开销 ~9%） |
| 用时 | 149.5 min ≈ 12 CU |
| 时间切分 valid | 5.5651@250 → 3.8854@2250 → **3.3097** 终值（ppl 27.4；最好 3.0502@9500） |
| 对照 | 旧 98M 在同一切分上是 **6.89** |

训练后暴露/修掉的三件事（都是"换模型必须重标定"类）：

1. **路由被 env 顶穿**：11-27 的 `CVLM_COMPLETE_BACKEND` 让 `/complete` 直接代理到 Qwen（`proxy_backend` 实际读 `CVLM_BACKEND_URL`），检索行/词级/98M 三层被绕过 → 删掉该 env，恢复三层。
2. **置信度门控是给旧模型标的**：新模型首 token 更分散（0.02–0.27），沿用 0.55/0.15 会把补全全挡空。改 `CVLM_GHOST_MIN_CONF=0.10`、新增 `CVLM_GHOST_MID_CONF=0.05`（原来硬编码 0.15）。
3. **检索索引泄漏**：valid 行有 **30.5%（18,830 行）** 出现在索引里（同篇旧版本/repos 重复行）→ 行级去重后才允许报数。

端到端（时间切分，n=60，去掉泄漏后）：

| 引擎/路由 | exact | match4 | semantic | p50 |
| --- | --- | --- | --- | --- |
| 旧 98M raw（:8787） | 5.0% | 10.0% | 7.5% | 47ms |
| 新 111M raw（:8787） | 1.67% | 6.7% | **20.0%** | 15ms |
| Qwen 顶替 ghost（11-27 现状） | 0.0% | 2.4% | 0.0% | 994ms |
| 新三层（:8788，去泄漏） | 1.67% | 8.3% | 20.0% | **18ms** |

诚实读法：**语义/困惑度大幅改善（ppl 27.4 vs 记忆型 0.14 / 未见数据 6.89），但"逐字复现下一行"反而下降**——旧模型的高分来自记忆；纠错仍然为负（sim_gain −0.78），是下一阶段要单独建模的部分。

## 9. 语料 v5.1：标准实现与权威文档（2026-12-09）

用户裁决：Linux / SQLite / C-C++-Rust-Zig 手册"标准的实现或文档很有价值"，纳入语料。

### 取舍（不这么做会把个人风格冲掉）

```text
 源              取材范围（有界）                                字符上限   实际
 ─────────────────────────────────────────────────────────────────────────────
 sqlite          src/*.{c,h,in,y,txt}（官方镜像，公共领域）         25M     7.7M
 rust_ref        reference/src/*.md（语言规范）                    25M     1.2M
 rust_book       book/src/*.md（教学最佳实践）                     25M     1.4M
 zig_std         lib/std/**/*.zig + doc/langref.html.in（MIT）     25M    13.7M
 linux           Documentation/ + mm/ + kernel/sched/ + fs/ +      30M    30.0M
                 include/linux/（GPL-2.0，仅本地私有模型）         （截断 5766 文件）
                                                              合计   53.9M
```

- 只用 **codeload tarball**（GitHub API 403 限流）；原件缓存 `Keepsake/code-cache`，不在仓库；
- 单文件 <600KB，跳过 test/fuzz/vendor/third_party；
- **权重 ×1**：代码只补领域骨架，个人写作面仍按 notes×5 / compose×4 / 提问×4 / nmem×3 加权。

### 效果（同一时间切分）

| 指标 | v5 | v5.1（+code） |
| --- | --- | --- |
| 加权训练流 | 165.1M 字符 | **219.1M 字符**（+32.7%） |
| token 流 | 77.27M | **99.50M**（+28.8%） |
| valid（时间切分） | 1,341 docs / 5.62M | 不变（code 无时间戳→全进 train，不泄漏） |

### 诚实边界
- 代码/文档提升的是**领域词表、API 惯用法、错误处理范式**，不是"我的文风"；个人面占比进一步被稀释（repos+code ≈ 97M，个人写作面 ≈ 2.6M 加权前）。
- GPL-2.0 / 公共领域 / MIT-Apache 的**训练使用**在本地私有模型上无分发问题；产物仍按 `PRIVACY.md` 只落本机与私有 ostore。
- 尚未训练验证；下一轮必须先跑四套时间切分评测，确认 code 权重没有把 style/completion 拉低。

## 10. 语料 v5.2：改为官方发布版 + 完整子树（修正 v5.1 的"半吊子"）

v5.1 被用户当场指出问题：拿 GitHub master 快照、按字节上限截断 → 选材随机
（截在目录中间）、版本不可复现。v5.2 重做，原则三条：

| 原则 | 做法 |
| --- | --- |
| 只用官方发布物 | kernel.org `linux-6.12.tar.xz`（sha256 校验通过）、`sqlite-src-3550000.zip`、`ftp.gnu.org` gcc-14.2.0 / glibc-2.40、`ziglang.org` zig-0.17.1；Rust Reference/Book 用 `git ls-remote` 固定 commit 再按 SHA 下载 |
| 完整子树，不做字节截断 | Linux 取 `fs/ mm/ block/ lib/ include/linux/ Documentation/{core-api,filesystems,mm,block}` 整目录；SQLite 取 `src/ ext/{fts5,rtree,misc}/ tool/ doc/`；GCC 取 `gcc/doc/*.texi + libstdc++ manual`；glibc 取 `manual/ string/ malloc/` |
| 可复现 | `code_manifest.json` 记 version/url/sha256/files/chars；抽样改为 **doc sha1 取模**（不是按字节截断） |

实测（完整子树，未截断）：

| 源 | 版本 | 文件 | 字符 |
| --- | --- | --- | --- |
| Linux | 6.12 | 5,974 | 82.0M |
| SQLite | 3550000 | 344 | 12.1M |
| Zig | 0.17.1 | 846 | 17.4M |
| GCC | 14.2.0 | 292 | 7.5M |
| glibc | 2.40 | 360 | 4.5M |
| Rust ref+book | commit-pinned | 231 | 2.3M |
| **合计** | | **8,047** | **125.9M** |

曝光控制与两阶段训练：

```text
 曝光量 = 权重/抽样，不是"把文件切一半"
   --code-frac 0.5   → 代码按 doc sha1 取一半（63.6M），仍全是完整文件
   all_weighted      228.3M 字符 → 105.6M token（v5 是 165.1M/77.3M）
   personal_weighted  15.3M 字符 →   4.8M token（只含手写/会话/批注）

 阶段一（广）：105.6M token 流，12000 步 ≈ 197M token ≈ 1.9 epoch
 阶段二（窄）：personal 4.8M token 流，600 步 ≈ 9.8M token ≈ 2.0 pass（lr 1e-5）
                —— 在低 lr 上把个人分布"回火"，避免靠 30× 权重硬灌导致背稿
```
