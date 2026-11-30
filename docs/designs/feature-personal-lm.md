# feature-personal-lm — ClipVault 个人小模型：打字补全 & 个人风格生成（设计稿 v1）

状态：**设计稿（D0 未开始）**。真源上下文：nmem（训练/应用架构 ASCII 图见 nmem memory：`ClipVault personal-lm 训练与应用架构`）。

## 一句话结论

在 ClipVault 新增 `personal-lm/` 子项目：**从零实现**一个 ~20–50M 参数的 decoder-only 小模型（Python/PyTorch 单文件训练，Rust/candle 推理进 http-front），语料 = clipflow.db 全量文本 + nmem 历史 + agent 会话日志，支持从最新 checkpoint 增量续训（内容持续增长 → 模型持续迭代）。落地两个功能：编辑器 ghost-text **打字补全**、**个人风格**文稿/技术方案初稿生成。

## 期望管理（诚实边界）

| 能力 | 从零小模型能做到吗 | 对策 |
| --- | --- | --- |
| 个人文风/词汇/句式模仿 | ✅ 核心卖点 | 小模型预训练足够 |
| 打字补全（续写、领域词） | ✅ | KV cache + 前缀缓存 |
| 技术方案完整生成 | ⚠️ 推理弱 | 阶段 2：LoRA 微调 Qwen3-0.6B / SmolLM2-360M 作为"方案引擎"，本模型只出"个人风格初稿"；或 RAG 兜底 |
| 语料规模匹配 | ✅ 当前 ~3MB 纯文本（≈200–300 万 token，中文为主），专有小模型规模正确 | 随内容增长增量续训 |

## 参考项目（2026-11-21 GitHub 已核实）

| 项目 | 角色 |
| --- | --- |
| karpathy/nanochat | 端到端训练 harness 参考（nanoGPT 继任者：tokenize→pretrain→finetune→eval→inference） |
| karpathy/llm.c | 纯 C 训练参考（可选练习） |
| karpathy/minbpe | BPE tokenizer 从零实现参考 |
| ml-explore/mlx + mlx-lm | Apple Silicon 原生训练 / LoRA 微调（阶段 2 用） |
| huggingface/candle | 纯 Rust 推理框架 → **部署进 http-front，运行时零 Python** |
| ggml-org/llama.cpp | GGUF 部署备选 |
| huggingface/smollm | 阶段 2 微调底座备选（135M/360M/1.7B，开放语料） |

## 架构总图

### 1) 训练管道（offline，Mac 上跑）

```
 clipflow.db            nmem 历史             agent 会话日志         笔记/文档文件
 (text/ocr/note/     (nmem API/FS 导出)      (trae_hooks/cc-      (cc-notes 等)
  judgment)                                   notes)
     │                    │                     │                    │
     └────────┬───────────┴──────────┬──────────┴─────────┬──────────┘
              ▼                      ▼                    ▼
   ┌──────────────────────────────────────────────────────────────┐
   │ personal-lm/data/  exporters → corpus/                       │
   │   去重(clip 相同 hash 只留一条) · 清洗 · 按来源分段标注          │
   └───────────────────────────┬──────────────────────────────────┘
                               ▼
   ┌──────────────────────────────────────────────────────────────┐
   │ personal-lm/train/tokenizer.py   自训 BPE vocab ~16k          │
   │   (minbpe 式从零实现，bytes 级，中文 3 bytes/字自动可学)          │
   └───────────────────────────┬──────────────────────────────────┘
                               ▼
   ┌──────────────────────────────────────────────────────────────┐
   │ personal-lm/train/model.py + train.py                        │
   │   decoder-only GPT: 8–12 层 · d=512 · ~20–50M 参数             │
   │   device = MPS (Mac) · 单文件训练脚本                          │
   │   ckpt v1 ──warm start──▶ ckpt v2 ──▶ ...  (增量续训)          │
   └───────────────────────────┬──────────────────────────────────┘
                               ▼
   ┌──────────────────────────────────────────────────────────────┐
   │ export → model.safetensors + tokenizer.json + config.json     │
   │          (版本号 = 训练日期 + 语料版本)                         │
   └───────────────────────────┬──────────────────────────────────┘
                               ▼  (复制到 CLIPVAULT_HOME/models/)
                        部署（见下图 2）
```

### 2) 应用架构（实施修订版：`cv-lm serve` 独立加载器）

> **实施决策（2026-11-22）**：浏览器日常入口是 Swift ClipVaultServer `:8080`
> （http-front `:80/:443` 未在日常路径上）。推理引擎改为独立进程
> **`cv-lm serve`（127.0.0.1:8788，LaunchAgent）**：Web UI 与其他 applet 都直接
> 调它（CORS 已开），http-front 保持零改动。bundle 支持热加载（manifest mtime）。

```
 web 编辑器 (notes-editor entry.js)          其他 applet (recallfs/*)
   │  打字… 防抖 260ms                            │
   ▼                                             ▼
 POST /complete {prefix}        POST /complete|/compose（CLI: cv-lm complete）
   │                                             │
   └───────────────────┬──────────────────────────┘
                       ▼
   ┌─────────────────────────────────────────────┐
   │ cv-lm serve  (127.0.0.1:8788, LaunchAgent)  │
   │  └─ cvlm-core (Rust/candle, metal)          │
   │      ├─ bundle: config+tokenizer+safetensors │
   │      │    ← CLIPVAULT_HOME/models/personal-lm│
   │      ├─ 自实现 transformer 前向（同 Python）  │
   │      └─ 热加载: manifest.json mtime 变更即重载 │
   └─────────────────────────────────────────────┘
                       │
                       ▼
   ghost text（灰色，Tab 接受） / 风格初稿（Mod-Shift-g）
```

### 3) 迭代闭环（内容增长 → 模型跟进）

```
 日常使用: clip + note + nmem 记忆持续增长
        │
        ▼ (定期或手动触发)
 exporter 增量导出 (自上次 watermark) ──▶ corpus vN+1
        │
        ▼
 续训: load ckpt vN ──train──▶ ckpt vN+1
        │
        ▼
 eval: held-out 困惑度 + 补全样例人工抽检
        │  通过
        ▼
 safetensors vN+1 ──▶ CLIPVAULT_HOME/models/ ──▶ http-front 热加载
        │
        ▼
 产品内两个功能自动升级，无需重启 daemon
```

## 分阶段实施

| 阶段 | 内容 | 产出 |
| --- | --- | --- |
| D0 | `data/export_clipflow.py`（db→corpus）+ `data/export_nmem.py` | 语料管道 |
| D1 | `train/tokenizer.py` 自训 BPE（vocab ~16k） | tokenizer.json |
| D2 | `train/model.py` + `train/train.py` 从零 GPT，MPS 训练 | ckpt + 困惑度基线 |
| D3 | `http-front` 内 candle 推理模块 + `/api/lm/*` 路由 | 本地推理可用 |
| D4 | Web UI：编辑器 ghost text + compose 面板 | 两功能上线 |
| D5 | 增量续训脚本 + checkpoint 版本管理 + 热加载 | 迭代闭环 |
| D6（阶段 2） | mlx-lm LoRA 微调 Qwen3-0.6B/SmolLM2-360M 做"方案引擎"，与个人风格模型混合 | 技术方案生成 |

## 非目标

- 不做云端训练/云端推理（模型与语料全部留在本地，符合 local-first 产品法）。
- 不追求通用对话能力；不替代 nmem（nmem 是记忆中心，本模型是文风/补全引擎）。
- 阶段 1 不引入 GGUF（candle 直接读 safetensors，链路更短、更利于"从零理解架构"）。

## 目录骨架

```
personal-lm/
  README.md               # 训练/复现/迭代手册
  .gitignore              # checkpoints/ corpus/ 不入库
  data/
    export_clipflow.py    # clipflow.db → corpus/
    export_nmem.py        # nmem API → corpus/
  train/
    tokenizer.py          # BPE（minbpe 式从零实现）
    model.py              # transformer 定义
    train.py              # 单文件训练循环（MPS）
    export_safetensors.py
  eval/
    perplexity.py
```

## 输入纠错（词典层）：门禁与反馈规范

状态：**已按 2026-11-30 实测重做**（`web/notes-spell.mjs` + `cvlm-core/src/retrieval.rs` + `notes-editor` 浮层）。

### 结论

旧实现（任意 2-4 字窗口 + 同音替换 + 行内 chip）在真实文本上不可用：**7.08% 的窗口都会给出建议**，
几乎全是跨词边界的垃圾（`靠本机→考本机`、`或笔记→活笔记`），合法词也被改（`语意→语义`、`不亮→不量`）；
拉丁侧 **16.5% 的代码标识符**被当作拼写错误（`ADD_TAGS→add_star`、`fringedb2→fringedb`）。
chip 还把「坏词 → 好词」塞进正文，边写边挤动排版。

重做后的三处根因修复，全部"宁可不提示，也不猜"：

| 层 | 旧 | 新 |
| --- | --- | --- |
| 判定单元 | 光标前 2-4 字窗口 | 拉丁=完整纯小写词；中文=分隔符前**恰好两个字**（更长窗口必然跨词边界） |
| 语义门禁 | 只看首个 bigram + 同音候选 | 整词 bigram 全通=用户的搭配→不纠；被替换的字必须在语料里**极罕见**（`RARE_MAX=8`），常用字同音替换一律不做 |
| 代码上下文 | 无 | 代码块/行内代码/路径/命令/驼峰/常量/带数字标识符/大写开头/URL 一律不判 |
| 反馈 | 正文内插入 chip | 可疑词加**虚线下划线** + 词上方浮层（overlay，不参与排版）；单击或 ⌘. 采纳，Esc=忽略并记住，继续打字即消失 |

拉丁侧同时补了召回与消歧：Damerau 距离（`wrold→world`、`teh→the`、`recieve→receive`），
距离优先、词频次之（旧计分让高频词抢走最近邻），同距离两名候选词频接近时**保持安静**（`wierd` 不再硬猜 wired/weird）。

### 实测（同一批语料：docs 中文句子 400 条 / 标识符 200 个 / 常见英文错拼 49 个）

```text
中文窗口误报     7.08%  → 0.00%（记彔→记录 仍能纠：生僻字滑落）
标识符误报      16.50%  → 0.50%（剩 Autolink 这类专有名词，前端已按大写开头过滤）
英文错拼召回      80%   → 86%（距离2的长词、3字母换位现在能抓）
```

浏览器实测（Chrome CDP，`ClipNotesEditor.mount` 真编辑器）：输入 `I recieve ` → `recieve` 出现虚线下划线，
浮层显示「receive ⌘. 采纳 · Esc 忽略」，DOM 里正文仍是 `I recieve`（零插入）；点击浮层 → 正文变 `I receive `；
`记彔，` → 浮层「记录」；`语意，` → 无任何提示。

### 诚实边界

- 中文只纠"生僻字滑落"这一种，`语议→语义` 这类常用字错字**故意不纠**（没有分词就没有词边界，改了就是猜）。
- 专有名词（`Autolink`）靠"大写开头不判"规避，句首大小写错误因此也不纠。
- 词表用 `/usr/share/dict/words`，含 `untill` 这类古拼写变体 → 这类错拼识别不出。
