#!/bin/bash
# 正解の文が分かる合成音声を作り、会議室・離れたマイク・雑音で劣化させた版を並べる。
# 使い方: scripts/measure/make-synthetic.sh [出力dir]
# 出力dirの既定は.superpowers/sdd/2026-12-16-measure/synthetic/（git管理外）。
# `say`は必ず-oでファイルへ出し、スピーカーから流さない。
#
# 素材
#   read-kyoko.wav / .ref.txt : docs/eval/read-aloud/ref.txtの本文（#行と空行を除く）をKyokoで読む
#   meeting4.wav / .ref.txt / .rttm : 同じ本文の各行を4人へ順に割り当て、行の間に0.3〜1.2秒の間を入れる
# 段階: 各素材に対し`<素材>__<段階>.wav`
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${1:-$ROOT/.superpowers/sdd/2026-12-16-measure/synthetic}"
REF="$ROOT/docs/eval/read-aloud/ref.txt"
DEGRADE="$ROOT/scripts/measure/degrade.swift"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

grep -v '^#' "$REF" | grep -v '^[[:space:]]*$' > "$WORK/body.txt"

# --- 単話者 ---
say -v Kyoko -f "$WORK/body.txt" -o "$WORK/read.aiff"
afconvert -f WAVE -d LEI16@16000 -c 1 "$WORK/read.aiff" "$OUT/read-kyoko.wav"
cp "$WORK/body.txt" "$OUT/read-kyoko.ref.txt"

# --- 会議（話者分離用） ---
# このMacの日本語の声（Eddy / Flo / Reed）はKyokoと同じ音声しか出さない（同じ文でAIFFのmd5が一致する）。
# 声の名前はそのまま渡し、話者を聞き分けられるよう声の高さ（pbas）・話速（-r）・再標本化の比で変える。
# 型は(声の名前, pbas, 再標本化の比, say -r)。make-eval-fixtures.shの会話と同じ作り方。
export OUT WORK
python3 -I - <<'PY'
import os, random, struct, subprocess, wave

OUT, WORK = os.environ["OUT"], os.environ["WORK"]
RATE = 16000
SEED = 20261216
SPEAKERS = [
    ("A", "Kyoko", None, 1.00, 190),
    ("B", "Eddy", 25, 0.84, 170),
    ("C", "Flo", 55, 1.14, 210),
    ("D", "Reed", 35, 0.92, 185),
]

def run(*cmd):
    subprocess.run(cmd, check=True)

def read_wav(path):
    with wave.open(path) as w:
        assert w.getnchannels() == 1 and w.getsampwidth() == 2
        return list(struct.unpack("<%dh" % w.getnframes(), w.readframes(w.getnframes())))

def write_wav(path, rate, samples):
    with wave.open(path, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate)
        w.writeframes(struct.pack("<%dh" % len(samples), *samples))

def utterance(index, voice, pbas, ratio, say_rate, text):
    spoken = (f"[[pbas {pbas}]]" if pbas is not None else "") + text
    aiff, raw, shifted, out = (os.path.join(WORK, f"m{index}{ext}") for ext in (".aiff", ".raw.wav", ".shift.wav", ".out.wav"))
    run("say", "-v", voice, "-r", str(say_rate), "-o", aiff, spoken)
    run("afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, raw)
    if ratio == 1.0:
        return read_wav(raw)
    # sample rateの表記だけ変えて16kHzへ変換し直すと、高さと声道の長さが同時に変わる
    write_wav(shifted, round(RATE * ratio), read_wav(raw))
    run("afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", shifted, out)
    return read_wav(out)

def trim(samples, threshold=164, margin=RATE * 30 // 1000):
    loud = [i for i, x in enumerate(samples) if abs(x) > threshold]
    if not loud:
        return samples
    return samples[max(0, loud[0] - margin): loud[-1] + 1 + margin]

lines = [l.rstrip("\n") for l in open(os.path.join(WORK, "body.txt"), encoding="utf-8")]
rng = random.Random(SEED)
mix, rttm, labelled, cursor = [], [], [], 0
for index, text in enumerate(lines):
    label, voice, pbas, ratio, say_rate = SPEAKERS[index % len(SPEAKERS)]
    gap = int(RATE * rng.uniform(0.3, 1.2))
    mix += [0] * gap
    cursor += gap
    samples = trim(utterance(index, voice, pbas, ratio, say_rate, text))
    rttm.append((cursor / RATE, len(samples) / RATE, label))
    labelled.append(f"[{label}] {text}")
    mix += samples
    cursor += len(samples)
mix += [0] * (RATE // 2)
write_wav(os.path.join(OUT, "meeting4.wav"), RATE, mix)
with open(os.path.join(OUT, "meeting4.rttm"), "w") as f:
    for start, duration, label in rttm:
        f.write(f"SPEAKER meeting4 1 {start:.3f} {duration:.3f} <NA> <NA> {label} <NA> <NA>\n")
with open(os.path.join(OUT, "meeting4.ref.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(labelled) + "\n")
PY

# --- 劣化の段階 ---
stage() { # 素材 段階 degradeの引数...
  local material="$1" name="$2"; shift 2
  swift "$DEGRADE" "$OUT/$material.wav" "$OUT/${material}__${name}.wav" "$@"
}
for material in read-kyoko meeting4; do
  cp "$OUT/$material.wav" "$OUT/${material}__clean.wav"
  stage "$material" near     --rt60 0.3 --distance-db 0  --noise fan    --snr 25 --laptop
  stage "$material" room     --rt60 0.6 --distance-db 6  --noise fan    --snr 15 --laptop
  stage "$material" far      --rt60 0.6 --distance-db 14 --noise babble --snr 10 --laptop
  stage "$material" far-hard --rt60 0.9 --distance-db 20 --noise babble --snr 5  --laptop
done

afinfo "$OUT"/*.wav | grep -E '^File:|estimated duration'
