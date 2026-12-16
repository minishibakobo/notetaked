#!/bin/bash
# synthetic/の`<素材>__<段階>.wav`を、notetaked benchで認識器へ流して正解に対して採点する。
# 使い方: scripts/measure/run-synthetic.sh [syntheticのdir]
# s-fast,s-precise（実時間）とs-batch（--fast-feed）を流し、score.rb --jsonで採点して
# <dir>/scores.tsv（素材 段階 engine CER 欠け 余分 置換 長い欠けの字数 確定の遅れ中央値 初回表示中央値）を作る。
# 直列に流す（認識器を同時に使うと互いの時刻を乱すため）。本文は標準出力に出さない。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DIR="${1:-$ROOT/.superpowers/sdd/2026-12-16-measure/synthetic}"
NOTETAKED="$ROOT/.build/release/notetaked"
SCORE="$ROOT/scripts/measure/score.rb"
RUNS="$DIR/runs"
mkdir -p "$RUNS"

printf '素材\t段階\tengine\tCER\t欠け\t余分\t置換\t長い欠けの字数\t確定の遅れ中央値\t初回表示中央値\n' > "$DIR/scores.tsv"

score_row() { # 素材 段階 engine tsv ref
  local material="$1" stage="$2" engine="$3" hyp="$4" ref="$5"
  ruby "$SCORE" --ref "$ref" --hyp "$hyp" --json | ruby -rjson -e '
    r = JSON.parse($stdin.read)
    dig = ->(*path) { path.reduce(r) { |v, k| v.is_a?(Hash) ? v[k] : nil } }
    cells = [ARGV[0], ARGV[1], ARGV[2], r["cer"], r["deletions"], r["insertions"], r["substitutions"],
             r["long_gap_chars"], dig.("final_delay_ms", "median"), dig.("first_volatile_delay_ms", "median")]
    puts cells.map { |c| c.nil? ? "-" : c }.join("\t")
  ' "$material" "$stage" "$engine" >> "$DIR/scores.tsv"
}

for wav in "$DIR"/*__*.wav; do
  base="$(basename "$wav" .wav)"
  material="${base%%__*}"
  stage="${base#*__}"
  ref="$DIR/$material.ref.txt"
  out="$RUNS/$base"
  rm -rf "$out"; mkdir -p "$out/realtime" "$out/fast"
  echo "[$base] realtime s-fast,s-precise"
  "$NOTETAKED" bench "$wav" --engines s-fast,s-precise --out-dir "$out/realtime" --realtime > "$out/realtime.log" 2>&1
  echo "[$base] fast-feed s-batch"
  "$NOTETAKED" bench "$wav" --engines s-batch --out-dir "$out/fast" --fast-feed > "$out/fast.log" 2>&1
  score_row "$material" "$stage" s-fast "$out/realtime/s-fast.tsv" "$ref"
  score_row "$material" "$stage" s-precise "$out/realtime/s-precise.tsv" "$ref"
  score_row "$material" "$stage" s-batch "$out/fast/s-batch.tsv" "$ref"
done
echo "done: $DIR/scores.tsv"
