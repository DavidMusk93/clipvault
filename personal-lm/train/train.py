#!/usr/bin/env python3
"""D2: personal-lm 训练循环（MPS / CPU，单文件）。

用法：
  .venv/bin/python train/train.py --steps 3000          # 从头训练
  .venv/bin/python train/train.py --resume-latest       # 增量续训（warm start）
  .venv/bin/python train/train.py --max-steps 30        # sanity run

checkpoint: checkpoints/ckpt_latest.pt（每 250 步 + 结束时）
日志: checkpoints/train_log.jsonl
"""
import argparse
import json
import math
import sys
import time
from pathlib import Path

import numpy as np
import torch

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from model import GPT

ROOT = HERE.parent
TOKENS_BIN = ROOT / "corpus" / "tokens.bin"
TOKENIZER_JSON = ROOT / "corpus" / "tokenizer.json"
CKPT_DIR = ROOT / "checkpoints"
LOG = CKPT_DIR / "train_log.jsonl"


def get_batch(data: np.ndarray, block: int, batch: int, device: str, rng: np.random.Generator):
    ix = rng.integers(0, len(data) - block - 1, size=batch)
    x = np.stack([data[i : i + block] for i in ix])
    y = np.stack([data[i + 1 : i + block + 1] for i in ix])
    to = lambda a: torch.from_numpy(a.astype(np.int64)).to(device)
    return to(x), to(y)



def t3_forward_step(model, opt, xb, yb, eta: float, mask: str, scaler=None):
    """T³：一个 step 内切 A/Q 两半，A 上做归一化 trial step，在 φ 上算 Q 的梯度。

    𝒈 = ½[∇L_A(θ) + ∇L_Q(φ)],  φ = θ − η·u_A,  u_A = P∇L_A / ‖P∇L_A‖
    只移动名字里含 `mask` 的权重（默认 "mlp."）。first-order：Q 的梯度不回传 shift。
    """
    half = xb.size(0) // 2
    xa, ya = xb[:half], yb[:half]
    xq, yq = xb[half:], yb[half:]

    params_all = list(model.named_parameters())

    # ---- 1) ∇L_A(θ) ----
    opt.zero_grad(set_to_none=True)
    _, loss_a = model(xa, ya)
    (scaler.scale(loss_a) if scaler and scaler.is_enabled() else loss_a).backward()
    g_a = {n: p.grad.detach().clone() for n, p in params_all if p.grad is not None}

    # ---- 2) 归一化方向 u（只取 mask 命中的矩阵）----
    sel = [(n, p) for n, p in params_all if mask in n and p.grad is not None]
    if not sel:
        raise SystemExit(f"[t3] mask '{mask}' 没有匹配到参数")
    norm = torch.sqrt(sum((p.grad.detach() ** 2).sum() for _, p in sel)).clamp_min(1e-12)
    u = {n: (p.grad.detach() / norm).clone() for n, p in sel}

    # ---- 3) θ → φ = θ − η·u ----
    with torch.no_grad():
        for n, p in sel:
            p.add_(u[n], alpha=-eta)

    # ---- 4) ∇L_Q(φ) ----
    opt.zero_grad(set_to_none=True)
    _, loss_q = model(xq, yq)
    (scaler.scale(loss_q) if scaler and scaler.is_enabled() else loss_q).backward()
    g_q = {n: p.grad.detach().clone() for n, p in params_all if p.grad is not None}

    # ---- 5) 还原 θ，写入平均梯度 ----
    with torch.no_grad():
        for n, p in sel:
            p.add_(u[n], alpha=+eta)
        for n, p in params_all:
            if n in g_a and n in g_q:
                p.grad = (g_a[n] + g_q[n]) / 2
            elif n in g_a:
                p.grad = g_a[n]
            elif n in g_q:
                p.grad = g_q[n]
    return loss_a.item(), loss_q.item()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--steps", type=int, default=3000)
    ap.add_argument("--block", type=int, default=512)
    ap.add_argument("--batch", type=int, default=32)
    ap.add_argument("--lr", type=float, default=3e-4)
    ap.add_argument("--warmup", type=int, default=100)
    ap.add_argument("--eval-every", type=int, default=250)
    ap.add_argument("--ckpt-every", type=int, default=250)
    ap.add_argument("--resume-latest", action="store_true")
    ap.add_argument("--max-steps", type=int, default=0, help="sanity run 上限")
    ap.add_argument("--tokens", default=str(TOKENS_BIN), help="token 流文件（v5 用 corpus/tokens_v2.bin）")
    ap.add_argument("--val-tokens", default="",
                    help="独立验证流（v5 时间切分：corpus/tokens_valid.bin）；缺省则取训练流尾部 1%%")
    ap.add_argument("--device", default="auto", help="auto|cuda|mps|cpu")
    ap.add_argument("--layers", type=int, default=8)
    ap.add_argument("--d-model", type=int, default=384)
    ap.add_argument("--heads", type=int, default=6)
    ap.add_argument("--bf16", action="store_true", help="MPS bf16 autocast（实测比 fp32 慢，默认关）")
    ap.add_argument("--seed", type=int, default=1337)
    ap.add_argument("--t3", action="store_true", help="T³（Training-Time Testing）meta-gradient step")
    ap.add_argument("--t3-eta", type=float, default=0.3, help="trial step 长度（归一化，论文 0.3）")
    ap.add_argument("--t3-mask", default="mlp.", help="参与 trial step 的权重名子串（默认只动 MLP）")
    ap.add_argument("--ckpt-name", default="ckpt_latest.pt", help="checkpoint 文件名（paired 实验用不同名字）")
    ap.add_argument("--resize-pos", action="store_true",
                    help="warm start 时把 pos_emb 线性插值到当前 --block（ctx 512→1024）")
    args = ap.parse_args()

    CKPT_DIR.mkdir(parents=True, exist_ok=True)
    torch.manual_seed(args.seed)
    np.random.seed(args.seed)
    if args.device == "auto":
        device = "cuda" if torch.cuda.is_available() else (
            "mps" if torch.backends.mps.is_available() else "cpu")
    else:
        device = args.device

    data = np.memmap(args.tokens, dtype=np.uint16, mode="r")
    if args.val_tokens:
        val_data = np.memmap(args.val_tokens, dtype=np.uint16, mode="r")
        train_data = data
    else:
        n_val = max(1000, len(data) // 100)
        val_data, train_data = data[-n_val:], data[:-n_val]
    print(f"[train] tokens: train={len(train_data):,} val={len(val_data):,} device={device}")

    tok_meta = json.loads(TOKENIZER_JSON.read_text())
    vocab_size = len(tok_meta["vocab"])

    model = GPT(vocab_size=vocab_size, block_size=args.block,
                n_layer=args.layers, d_model=args.d_model, n_head=args.heads)
    model.to(device)
    print(f"[train] params: {model.num_params()/1e6:.1f}M")

    step0 = 0
    ckpt_path = CKPT_DIR / args.ckpt_name
    if args.resume_latest:
        ck = ckpt_path
        if ck.exists():
            payload = torch.load(ck, map_location=device, weights_only=False)
            state = payload["model"]
            old_pos = state.get("pos_emb.weight")
            if old_pos is not None and old_pos.shape[0] != args.block:
                if not args.resize_pos:
                    raise SystemExit(
                        f"[train] pos_emb {old_pos.shape[0]} != block {args.block}；"
                        "加 --resize-pos 做线性插值")
                import torch.nn.functional as Fn

                new = Fn.interpolate(old_pos.unsqueeze(0).transpose(1, 2),
                                     size=args.block, mode="linear", align_corners=False
                                     ).transpose(1, 2).squeeze(0)
                state = dict(state)
                state["pos_emb.weight"] = new
                print(f"[train] pos_emb {old_pos.shape[0]} → {args.block}（线性插值）")
            model.load_state_dict(state)
            step0 = payload["step"]
            print(f"[train] resumed ckpt @ step {step0}")

    opt = torch.optim.AdamW(model.parameters(), lr=args.lr, betas=(0.9, 0.95), weight_decay=0.1)
    if args.resume_latest and ckpt_path.exists():
        payload = torch.load(ckpt_path, map_location=device, weights_only=False)
        if "opt" in payload:
            opt.load_state_dict(payload["opt"])

    # --steps 语义：续训时表示"再跑这么多步"（warm start 后累加），从头训练时是总步数
    total_steps = args.steps + step0 if step0 > 0 else args.steps
    rng = np.random.default_rng(1337)
    use_bf16 = args.bf16 or (device == "cuda")  # CUDA 上默认开 bf16（快 3-5x）；
    # T4 等 bf16 不支持的卡自动回退 fp16（下方 autocast dtype 决定）
    amp_dtype = torch.bfloat16 if torch.cuda.is_bf16_supported() else torch.float16
    scaler = torch.amp.GradScaler("cuda", enabled=(device == "cuda" and amp_dtype == torch.float16))
    t0 = time.time()

    @torch.no_grad()
    def eval_val() -> float:
        model.eval()
        losses = []
        for _ in range(8):
            xb, yb = get_batch(val_data, args.block, args.batch, device, rng)
            with torch.autocast(device, dtype=amp_dtype, enabled=use_bf16):
                _, loss = model(xb, yb)
            losses.append(loss.item())
        model.train()
        return sum(losses) / len(losses)

    if step0 > 0:
        print(f"[train] val@resume {eval_val():.4f}")

    model.train()
    logf = LOG.open("a")
    for step in range(step0, total_steps):
        # cosine + warmup —— 一律相对 step0（续训时从 lr 起点重新退火，
        # 否则会按"绝对步数"落到余弦尾部，实际 lr 只有目标值的 1/3，
        # 训练等于空转；2026-12-09 实测踩过）
        done = step - step0
        total_new = max(1, total_steps - step0)
        lr = args.lr
        if done < args.warmup:
            lr = args.lr * (done + 1) / args.warmup
        else:
            p = (done - args.warmup) / max(1, total_new - args.warmup)
            lr = args.lr * (0.05 + 0.95 * 0.5 * (1 + math.cos(math.pi * min(p, 1.0))))
        for g in opt.param_groups:
            g["lr"] = lr

        xb, yb = get_batch(train_data, args.block, args.batch, device, rng)
        if args.t3:
            with torch.autocast(device, dtype=amp_dtype, enabled=use_bf16):
                la, lq = t3_forward_step(model, opt, xb, yb, args.t3_eta, args.t3_mask, scaler)
            loss = type("L", (), {"item": lambda self: (la + lq) / 2})()  # 日志用
            if scaler.is_enabled():
                scaler.unscale_(opt)
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
            opt.step()
            if scaler.is_enabled():
                scaler.update()
        else:
            with torch.autocast(device, dtype=amp_dtype, enabled=use_bf16):
                _, loss = model(xb, yb)
            opt.zero_grad(set_to_none=True)
            if scaler.is_enabled():
                scaler.scale(loss).backward()
                scaler.unscale_(opt)
                torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
                scaler.step(opt)
                scaler.update()
            else:
                loss.backward()
                torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
                opt.step()

        if step % 10 == 0 or step == total_steps - 1:
            dt = time.time() - t0
            tps = (step - step0 + 1) * args.batch * args.block / max(dt, 1e-6)
            msg = {"step": step, "loss": round(loss.item(), 4), "lr": round(lr, 6),
                   "tok/s": int(tps), "t3": args.t3}
            print(f"[train] step {step}/{total_steps} loss {msg['loss']} "
                  f"lr {msg['lr']} {msg['tok/s']} tok/s", flush=True)
            logf.write(json.dumps(msg) + "\n")
            logf.flush()

        if (step + 1) % args.eval_every == 0 or step == total_steps - 1:
            v = eval_val()
            print(f"[train] val loss {v:.4f} (ppl {math.exp(v):.1f})", flush=True)
            logf.write(json.dumps({"step": step, "val": round(v, 4)}) + "\n")
            logf.flush()

        if (step + 1) % args.ckpt_every == 0 or step == total_steps - 1:
            torch.save({"model": model.state_dict(), "opt": opt.state_dict(),
                        "step": step + 1, "config": model.config,
                        "tokenizer": str(TOKENIZER_JSON)},
                       ckpt_path)

    print(f"[train] done in {(time.time()-t0)/60:.1f} min → {ckpt_path}")


if __name__ == "__main__":
    main()
