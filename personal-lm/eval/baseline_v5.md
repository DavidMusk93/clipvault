# v5 前置基线（2026-12-08，mac-work M5 Pro，实测）

对比对象：`all_weighted` 语料 11-27 版（195.7MB）、98M 模型 v20000、Qwen3-1.7B v3。
本文件是"重训前"的证据锚点；重训后同一批评测必须重跑。

## 1. 延迟（同一批 6 条前缀，POST /complete，max_tokens 24）

| 端点 | 引擎 | p50 | p90 | 备注 |
| --- | --- | --- | --- | --- |
| `:8788` | cv-lm 代理 → `:8790` Qwen（`source: qwen`） | **994ms** | 1089ms | 当前 ghost 实际走这里 |
| `:8787` | 98M + MLX 自定义引擎 | **29ms** | 68ms | 快，但 3/6 前缀直接空 |

## 2. 补全质量（`eval/autocomplete.py`，gold = compose 最新 42 条）

| 端点 | exact | match4 | lcp |
| --- | --- | --- | --- |
| `:8788`（Qwen 兜底 ghost，现状） | **0.0%** | 2.4% | 4.3% |
| `:8787`（98M 直连） | 26.2% | 26.2% | 27.8% |

历史对照：11-23 记录 98M + 检索行 + 词级三层的 `/complete` exact **89.2%**（同一脚本族）。
差异来源：11-27 "ghost 全切 Qwen" 把 `/complete` 主路径改成 `:8790`，检索/词级层不再参与，
而 1.7B 4bit LoRA 在 24 token 贪心下给出的多是碎渣。

## 3. 实际输出样本（同一批前缀）

| 前缀 | `:8788`（Qwen） | `:8787`（98M） |
| --- | --- | --- |
| `# 周会纪要…下一步计划：\n- ` | `1.1.0.1000 修复：修复当前周会中提到的bug，更新文档。` | 空（conf 0.22 < 门禁 0.55） |
| `index design for high cardinality column\n我们为什么要` | `index index index？` | `把一个存储` |
| `The main issue was that the reader ` | `100% got the data, but the writer never got it…` | 空 |
| `doubao 升级 26/12/04-07\n这次改动的风险是` | `：doubao 集群的 10% 机器（即 10 台）会停止写入。` | ` ` |
| `def build_index(column: str) ->` | `dict:` | ` // ` |
| `- 迭代复盘：这次最该修的是` | `什么？为什么没有修好？` | 空 |

读法：Qwen 有"像人话"的表面（第 4、6 条命中），但中文语义是猜的（第 2 条纯重复）；
98M 几乎没有可用的语义，只在记忆过的形态上复现，且置信度门禁把它挡成空。

## 4. 结论（对 v5 的直接含义）

1. **ghost 不能吃 1.7B**：994ms 与"碎渣输出"同时出现，产品侧不可用。
2. 98M 的 29ms 是唯一能守住交互延迟的档位，但**必须换语料重训**（当前 val_loss 0.1416 = 记忆）。
3. 11-23 的 89.2% 依赖"检索行 + 词级 + 98M"三层协同；11-27 切 Qwen 后这层协同失效 →
   v5 路由要把三层恢复为主路径，Qwen 只做"停顿后的整行建议"。
4. 现有 autocomplete 评测把 gold 取自 compose 最新版 → 仍是训练集内指标；v5 必须换时间切分。

原始数据：`eval/auto_v5pre_local8788.json`、`eval/auto_v5pre_local8787.json`。
