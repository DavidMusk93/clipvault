#!/usr/bin/env bash
# t3_ablation.sh — T³ paired 消融（同 seed、同数据序，只差 --t3）
#
#   bash colab/t3_ablation.sh start [steps]     # 建会话 + 传料 + 起跑（先 baseline 后 t3）
#   bash colab/t3_ablation.sh poll              # 看两条曲线
#   bash colab/t3_ablation.sh pull              # 拉回 val 曲线到 eval/t3_ablation/
#   bash colab/t3_ablation.sh stop
#
# 为什么要在 Colab 做：本机 MPS 只有 7.5k tok/s，且训练会饿死推理；L4 上 36–41k。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PLM="$(cd "$HERE/.." && pwd)"
SESSION="${CVLM_T3_SESSION:-pt3}"
VM="/content"
STEPS="${2:-2000}"
CMD="${3:-start}"

EX () { echo "$2" | colab exec -s "$SESSION" | tail -n "${3:-3}"; }

case "$CMD" in
  start)
    if colab sessions 2>/dev/null | grep -q "$SESSION"; then
      echo "[t3] 复用会话 $SESSION"
    else
      colab new -s "$SESSION" --gpu L4
    fi
    colab install -s "$SESSION" torch numpy safetensors >/dev/null
    EX prep "import os
for d in ('$VM/train','$VM/corpus','$VM/checkpoints','$VM/abl'):
    os.makedirs(d, exist_ok=True)
print('dirs ok')" 2
    colab upload -s "$SESSION" "$PLM/train/model.py"     "$VM/train/model.py" >/dev/null
    colab upload -s "$SESSION" "$PLM/train/tokenizer.py" "$VM/train/tokenizer.py" >/dev/null
    colab upload -s "$SESSION" "$PLM/train/train.py"     "$VM/train/train.py" >/dev/null
    colab upload -s "$SESSION" "$PLM/corpus/tokenizer.json" "$VM/corpus/tokenizer.json" >/dev/null
    echo "[t3] 准备 tokens（gzip + 16MB 分片；直传大会 500）"
    gzip -9 -c "$PLM/corpus/tokens_v2.bin" > /tmp/t3-tokens.bin.gz
    rm -f /tmp/t3part_a*; split -b 16m -d -a 2 /tmp/t3-tokens.bin.gz /tmp/t3part_a
    for part in /tmp/t3part_a*; do
      name="$(basename "$part")"
      for try in 1 2 3; do
        if colab upload -s "$SESSION" "$part" "$VM/corpus/$name" >/dev/null 2>&1; then break; fi
        echo "[t3] upload $name retry $try"; sleep 3
      done
    done
    EX cat "import glob
parts=sorted(glob.glob('$VM/corpus/t3part_a*'))
out='$VM/corpus/tokens_v2.bin.gz'
with open(out,'wb') as o:
    for p in parts: o.write(open(p,'rb').read())
print('joined', len(parts), 'parts ->', __import__('os').path.getsize(out))" 3
    colab upload -s "$SESSION" "$PLM/corpus/tokens_valid.bin" "$VM/corpus/tokens_valid.bin" >/dev/null
    EX gunzip "import gzip,os,shutil
src='$VM/corpus/tokens_v2.bin.gz'; dst='$VM/corpus/tokens_v2.bin'
if not (os.path.exists(dst) and os.path.getsize(dst) > 100_000_000):
    with gzip.open(src,'rb') as f, open(dst,'wb') as o: shutil.copyfileobj(f,o)
print('tokens', os.path.getsize(dst))" 2
    EX launch "import subprocess
common = ['python','$VM/train/train.py','--steps','$STEPS','--device','cuda',
          '--block','1024','--batch','16','--layers','12','--d-model','768','--heads','12',
          '--lr','3e-4','--warmup','400','--seed','42',
          '--tokens','$VM/corpus/tokens_v2.bin','--val-tokens','$VM/corpus/tokens_valid.bin',
          '--eval-every','200','--ckpt-every','10000']
sh = 'set -e; cd $VM; ' + ' '.join(common) + ' --ckpt-name abl_base.pt > $VM/abl/base.out 2>&1; ' + \
     ' '.join(common) + ' --t3 --ckpt-name abl_t3.pt > $VM/abl/t3.out 2>&1; echo DONE > $VM/abl/done'
open('$VM/abl/run.sh','w').write(sh)
p = subprocess.Popen(['bash','$VM/abl/run.sh'], cwd='$VM',
                     stdout=open('$VM/abl/run.out','w'), stderr=subprocess.STDOUT,
                     start_new_session=True)
print('launched', p.pid, 'steps', '$STEPS')" 3
    ;;
  poll)
    EX poll "import os
for f in ('base','t3'):
    p=f'$VM/abl/{f}.out'
    if os.path.exists(p):
        L=open(p).read().splitlines()
        v=[l for l in L if 'val loss' in l]
        print(f, '|', L[-1] if L else '', '| vals', [x.split('val loss ')[1].split(' ')[0] for x in v][-6:])
    else:
        print(f, 'not started')
print('done' if os.path.exists('$VM/abl/done') else 'running')" 6
    ;;
  pull)
    mkdir -p "$PLM/eval/t3_ablation"
    for f in base t3; do
      colab download -s "$SESSION" "$VM/abl/$f.out" "$PLM/eval/t3_ablation/$f.out" >/dev/null
      echo "[t3] pulled $f.out"
    done
    ;;
  stop)
    colab stop -s "$SESSION" || true
    ;;
  *) echo "用法: $0 start [steps] | poll | pull | stop"; exit 1 ;;
esac
