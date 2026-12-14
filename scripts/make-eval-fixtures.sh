#!/bin/bash
# 計測用の音声fixtureを作る。`say`は必ず-oでファイルへ出し、スピーカーから流さない。
# soxは入れていない環境があるため、無音はperlでWAVヘッダーを書いて作る。
# 複数話者の会話（`conv-*.wav`と正解の話者区間`conv-*.rttm`）と、雑音・小さな声は末尾でpython3が組み立てる。
# 出力先は既定でリポジトリのfixture dir。`OUT=<dir>`で別の場所へ作れる（既存のfixtureを書き換えずに確かめたい時）。
set -euo pipefail

VOICE="${VOICE:-Kyoko}"
OUT="${OUT:-$(cd "$(dirname "$0")/.." && pwd)/Tests/NotetakeEngineTests/Fixtures/eval}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

# 名前<TAB>正解の文。正解の.txtはsayへ渡した文そのもの
sentences=(
  "plain	今日は朝から天気が良く、近所の公園まで散歩に出かけました。"
  "schedule	会議は来週の火曜日、午後三時から第二会議室で行います。資料は前日までに共有してください。"
  "proper-nouns	Omarchyを入れたノートパソコンで、notetakedとFluidAudioの動作を確認しました。"
  "company-person	カルタホールディングスの田中さんと、新しい文字起こしの仕組みについて打ち合わせをしました。"
  "tech-terms	Swiftの並行処理では、アクターを使ってデータ競合を避けます。"
  "long	今朝は少し早く目が覚めたので、コーヒーを淹れてから、昨日の打ち合わせの内容を整理することにしました。まず、録音した音声を文字に起こして、誰がどの話題について話したのかを確認します。次に、決まったことと、まだ決まっていないことを分けて、それぞれの担当者と期限を書き出します。文字起こしの精度が低いと、固有名詞や数字が間違ったまま共有されてしまうため、必ず元の音声と見比べて直します。最後に、整理した内容を短くまとめて、チームのみなさんに送ります。この作業を毎回手で行うのは大変なので、できるだけ自動で正しく文字に起こせる仕組みがあると助かります。そのためにも、改修の前と後で、どれだけ文字の誤りが減ったかを、同じ音声で何度でも測れるようにしておくことが大切です。"
)

for entry in "${sentences[@]}"; do
  name="${entry%%$'\t'*}"
  text="${entry#*$'\t'}"
  say -v "$VOICE" -o "$WORK/$name.aiff" "$text"
  afconvert -f WAVE -d LEI16@16000 -c 1 "$WORK/$name.aiff" "$OUT/$name.wav"
  printf '%s' "$text" > "$OUT/$name.txt"
done

# 無音30秒（16kHz mono 16bit）。正解は空
perl -e '
  my $rate = 16000; my $seconds = 30; my $bytes = $rate * 2 * $seconds;
  print "RIFF", pack("V", 36 + $bytes), "WAVEfmt ", pack("VvvVVvv", 16, 1, 1, $rate, $rate * 2, 2, 16),
        "data", pack("V", $bytes), "\0" x $bytes;
' > "$OUT/silence.wav"
: > "$OUT/silence.txt"

afinfo "$OUT"/*.wav | grep -E '^File:|estimated duration'

# --- 複数話者の会話（話者分離の評価用） ---
# このMacで`say -v '?'`に出る日本語の声（Eddy / Flo / Reed / ...）は、実際にはKyokoと同じ音声しか出さない
# （同じ文で全声のAIFFのmd5が一致する）。そのため声は`[[pbas]]`（声の高さ）・`-r`（話速）と、
# 出来た音声のsample rateを読み替える再変換（高さと声道の長さが同時に変わる）で変えて、話者を作る。
# 正解の話者区間は、各発話をafconvertで16kHz monoにしたファイルの実際のsample数から作る。
# 発話の前後の無音（閾値0.5%以下）は、区間に入れないよう30msだけ残して削る。
export OUT WORK
python3 -I - <<'PY'
import os, struct, subprocess, wave

OUT, WORK = os.environ["OUT"], os.environ["WORK"]
RATE = 16000
# 話者の型: (pbas, 再変換の比率, say -r)。pbasがNoneならKyokoの既定の高さ
VOICES = {
    "f1": (None, 1.00, 190), "m1": (25, 0.84, 170), "f2": (55, 1.14, 210), "m2": (35, 0.92, 185),
    "f3": (45, 1.06, 200), "m3": (20, 0.78, 160), "f4": (None, 0.95, 225),
    # 1人が調子を変えて話す型。同じ声の高さの周りで、話速・高さ・声道の長さを少しずつ揺らす
    # 検証用の3人（conv-3-wide）。高さ・話速・声道の差を、f3 / m3 / f4の間より広げる（m4は近すぎて材料にならなかった）。
    # 高く速く声道が短い / 低く遅く声道が長い / 中間
    "f5": (65, 1.25, 235), "m5": (10, 0.70, 140), "n5": (50, 1.00, 175),
    "v1": (None, 1.00, 185), "v2": (35, 0.96, 205), "v3": (45, 1.04, 170), "v4": (30, 0.98, 215),
    "v5": (None, 1.03, 195), "v6": (40, 0.95, 175),
}

# 会話ごとの発話。(話者, 型, 直前の無音ms, 文)。話者の間は重ならない
CONVERSATIONS = {
    "conv-2-alternate": [
        ("A", "f1", 400, "おはようございます。昨日の打ち合わせの議事録は、もう確認していただけましたか。"),
        ("B", "m1", 350, "はい、先ほど読みました。決まったことが整理されていて、とても分かりやすかったです。"),
        ("A", "f1", 300, "ありがとうございます。それで、来週の発表の準備なんですが、資料の担当を決めたいと思っています。"),
        ("B", "m1", 450, "そうですね。私は全体の構成を考えますので、データの集計をお願いできますか。"),
        ("A", "f1", 300, "分かりました。金曜日までに、表とグラフを作って共有します。"),
        ("B", "m1", 400, "助かります。文字起こしの精度の比較も、入れておきたいですね。"),
        ("A", "f1", 350, "それなら、改修の前と後で、同じ音声を使って数字を出しましょう。"),
        ("B", "m1", 300, "いいですね。数字が揃えば、説得力のある説明になると思います。"),
        ("A", "f1", 500, "では、今日の午後にもう一度集まって、進み具合を確認しましょうか。"),
        ("B", "m1", 350, "はい、三時に会議室で大丈夫です。よろしくお願いします。"),
    ],
    "conv-2-long": [
        ("C", "f2", 400, "今回の改修について、最初から順番に説明しますね。まず、これまでは録音した音声を、そのまま一人の話者としてまとめてしまうことが多くて、会議の記録を読んでも、誰が何を言ったのか分からないという問題がありました。そこで、収録の後にもう一度、音声の全体を解析して、話者ごとの区間を求め直す仕組みを入れました。この仕組みでは、声の特徴を数字に直して、近いものを同じ人として集めていきます。"),
        ("D", "m3", 300, "はい。"),
        ("C", "f2", 250, "ただ、同じ人でも、声の調子が変わると、別の人として数えてしまうことがあるんです。"),
        ("D", "m3", 300, "なるほど。それは困りますね。"),
        ("C", "f2", 300, "そうなんです。だから、合成した音声で会話を作って、正解の区間と比べて、誤りの割合を測ります。"),
        ("D", "m3", 350, "どうやって確かめるんですか。"),
        ("C", "f2", 300, "同じ音声を何度でも測れるので、設定を変えるたびに、数字で良し悪しを比べられます。"),
        ("D", "m3", 300, "よく分かりました。"),
    ],
    "conv-3-backchannel": [
        ("A", "f1", 400, "今日は、新しい機能の進み具合について、順番に報告をお願いします。"),
        ("B", "m1", 350, "はい。私の担当の画面は、先週の時点で七割ほど出来ています。残りは、エラーが出た時の表示です。"),
        ("A", "f1", 250, "なるほど。"),
        ("C", "f2", 300, "私の方は、保存の仕組みを直しています。途中で止まっても、それまでの結果が残るようにしました。"),
        ("B", "m1", 250, "それは助かります。"),
        ("A", "f1", 250, "そうですね。"),
        ("C", "f2", 350, "ただ、実機での確認がまだなので、来週に試す予定です。"),
        ("A", "f1", 300, "はい、分かりました。では、実機の確認は、金曜日までにお願いします。"),
        ("B", "m1", 250, "了解です。"),
        ("C", "f2", 250, "はい。"),
        ("A", "f1", 400, "ありがとうございます。他に、困っていることはありますか。"),
        ("B", "m1", 300, "特にありません。"),
        ("C", "f2", 300, "私もありません。"),
    ],
    "conv-4-meeting": [
        ("A", "f1", 400, "それでは、定例の会議を始めます。今日の議題は、新しい文字起こしの仕組みの評価結果です。"),
        ("B", "m1", 350, "では、私から報告します。同じ音声で測ったところ、文字の誤りは、改修の前より、およそ二割減りました。"),
        ("C", "f2", 400, "その二割は、どの音声で測った値ですか。"),
        ("B", "m1", 300, "合成した音声と、実際に収録した会議の音声の、両方です。"),
        ("D", "m2", 400, "実際の会議の音声では、話者の分離も確認しましたか。"),
        ("B", "m1", 300, "いいえ、そこはまだです。次の週に確認します。"),
        ("A", "f1", 350, "分かりました。では、確認の担当は、田中さんにお願いします。"),
        ("D", "m2", 350, "はい、引き受けます。結果は、木曜日までにまとめます。"),
        ("C", "f2", 400, "私は、評価の表を整えて、共有の場所に置いておきます。"),
        ("A", "f1", 300, "お願いします。他に、決めておくことはありますか。"),
        ("B", "m1", 350, "次の会議は、来週の同じ時間でいかがでしょうか。"),
        ("D", "m2", 300, "大丈夫です。"),
        ("C", "f2", 250, "私も大丈夫です。"),
        ("A", "f1", 350, "では、今日はここまでにします。ありがとうございました。"),
    ],
    "mono-long": [
        ("A", "v1", 400, "今日は、これまで取り組んできた話者分離の改修について、最初から順番に振り返ってみたいと思います。きっかけは、会議の記録を読み返した時に、同じ人の発言が、いくつもの別の人の発言として並んでいたことでした。これでは、誰が何を決めたのかが分からず、後から内容を確かめることができません。そこで、まず原因を調べるために、声の特徴を数字に直して、近いものを集める仕組みの動きを、一つずつ確かめました。すると、声の調子が少し変わっただけでも、別の人として数えられてしまう場合があることが分かりました。次に、その判断の厳しさを決める値を変えながら、同じ音声で何度も測り直しました。値を緩めすぎると、今度は別の人がまとめて一人になってしまうので、両方の誤りが少ない範囲を探す必要があります。最後に、測った結果を表にまとめて、いちばん誤りの少ない設定を選びました。これで、収録の後に、誰がどの順番で話したのかを、読みやすい形で確かめられるようになります。"),
    ],
    # 1人が調子を変えて話す。期待する話者数は1
    "mono-varied": [
        ("A", "v1", 400, "おはようございます。今日は、これまでの作業の進み具合について、順番にお話しします。"),
        ("A", "v2", 350, "まず、先週お願いしていた集計は、予定どおり金曜日に終わりました。結果は、共有の場所に置いてあります。"),
        ("A", "v3", 350, "次に、気になっていた点ですが、同じ人の声が、途中から別の人のように扱われることがありました。"),
        ("A", "v4", 350, "原因を調べたところ、声の調子や話す速さが変わると、特徴が少しずれてしまうことが分かりました。"),
        ("A", "v5", 350, "そこで、判断の厳しさを変えながら、同じ音声で何度も確かめています。まだ途中ですが、傾向は見えてきました。"),
        ("A", "v6", 350, "緩めすぎると、別の人が一人にまとまってしまうので、ちょうどよい範囲を探しているところです。"),
        ("A", "v2", 350, "来週の前半には、検証用の音声でも確かめて、結果をまとめるつもりです。"),
        ("A", "v1", 350, "何か気になる点があれば、遠慮なく声をかけてください。以上です。ありがとうございました。"),
    ],
    # 調整に使わず、検証だけに使う会話。文は他の会話で使っていない。声の型はf3 / f4が検証用だけで、m3はconv-2-longと共用
    # 検証用の2本目。声の型を3人とも広げた（高く速い / 低く遅い / 中間）。文は他で使っていない
    "conv-3-wide": [
        ("A", "f5", 400, "おはようございます。先月から続けている、機器の入れ替えの件ですが、進み具合を共有させてください。"),
        ("B", "m5", 450, "お願いします。こちらでは、古い機器の撤去が、ちょうど終わったところです。"),
        ("C", "n5", 400, "新しい機器への移行は、来週の水曜日に行う予定です。事前の連絡は済ませてあります。"),
        ("A", "f5", 300, "助かります。"),
        ("B", "m5", 450, "ただ、一部の部署から、作業の時間帯を変えてほしいという要望が出ています。"),
        ("C", "n5", 350, "夜間であれば問題ないそうなので、その時間で調整しましょう。"),
        ("A", "f5", 300, "分かりました。では、夜の九時から始める想定で、案内を作り直します。"),
        ("B", "m5", 400, "了解しました。作業の担当者にも、同じ内容を伝えておきます。"),
        ("C", "n5", 300, "お願いします。"),
        ("A", "f5", 400, "ほかに、確認しておくことはありますか。"),
        ("B", "m5", 450, "特にありません。"),
        ("C", "n5", 300, "こちらもありません。ありがとうございました。"),
    ],
    "conv-3-holdout": [
        ("A", "f3", 400, "お疲れさまです。先週お願いした、会議の録音の整理は、進んでいますか。"),
        ("B", "m3", 350, "はい、半分ほど終わりました。残りは、今週の末までに片付けます。"),
        ("A", "f3", 250, "助かります。"),
        ("C", "f4", 400, "少し、よろしいでしょうか。録音の中に、小さな声で話している人がいて、聞き取りにくいところがあります。"),
        ("B", "m3", 300, "そこは、音量を上げて、もう一度聞いてみましょう。"),
        ("C", "f4", 300, "ありがとうございます。それから、聞き取れなかった部分は、前後の話の流れから、補っておきますね。"),
        ("A", "f3", 250, "はい。"),
        ("B", "m3", 350, "ただ、推測で書いた部分には、印を付けておいてください。後で、本人に確かめられるようにしたいので。"),
        ("C", "f4", 300, "分かりました。そうします。"),
        ("A", "f3", 400, "では、整理が終わったら、まとめて共有してください。よろしくお願いします。"),
        ("B", "m3", 250, "了解です。"),
        ("C", "f4", 250, "はい、承知しました。"),
    ],
}

def run(*cmd):
    subprocess.run(cmd, check=True)

def read_wav(path):
    with wave.open(path) as w:
        assert w.getnchannels() == 1 and w.getsampwidth() == 2
        return w.getframerate(), list(struct.unpack("<%dh" % w.getnframes(), w.readframes(w.getnframes())))

def write_wav(path, rate, samples):
    with wave.open(path, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(rate)
        w.writeframes(struct.pack("<%dh" % len(samples), *samples))

def utterance(index, voice_key, text, base):
    pbas, ratio, say_rate = VOICES[voice_key]
    spoken = (f"[[pbas {pbas}]]" if pbas is not None else "") + text
    aiff, raw, shifted = (os.path.join(WORK, f"{base}-{index}{ext}") for ext in (".aiff", ".raw.wav", ".shift.wav"))
    run("say", "-v", "Kyoko", "-r", str(say_rate), "-o", aiff, spoken)
    run("afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, raw)
    if ratio == 1.0:
        _, samples = read_wav(raw)
        return samples
    # sample rateの表記だけ変えて16kHzへ変換し直すと、再生が速く（遅く）なり、高さと声道の長さが同時に変わる
    _, samples = read_wav(raw)
    write_wav(shifted, round(RATE * ratio), samples)
    out = os.path.join(WORK, f"{base}-{index}.out.wav")
    run("afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", shifted, out)
    return read_wav(out)[1]

def trim(samples, threshold=164, margin=RATE * 30 // 1000):
    loud = [i for i, x in enumerate(samples) if abs(x) > threshold]
    if not loud:
        return samples
    return samples[max(0, loud[0] - margin): loud[-1] + 1 + margin]

for name, turns in CONVERSATIONS.items():
    mix, rttm, cursor = [], [], 0
    for index, (speaker, voice_key, gap_ms, text) in enumerate(turns):
        gap = RATE * gap_ms // 1000
        mix += [0] * gap
        cursor += gap
        samples = trim(utterance(index, voice_key, text, name))
        rttm.append((cursor / RATE, len(samples) / RATE, speaker))
        mix += samples
        cursor += len(samples)
    mix += [0] * (RATE // 2)
    write_wav(os.path.join(OUT, f"{name}.wav"), RATE, mix)
    with open(os.path.join(OUT, f"{name}.rttm"), "w") as f:
        for start, duration, speaker in rttm:
            f.write(f"SPEAKER {name} 1 {start:.3f} {duration:.3f} <NA> <NA> {speaker} <NA> <NA>\n")
    print(f"{name}: {len(mix) / RATE:.1f}s, {len(set(s for _, _, s in rttm))} speakers, {len(rttm)} turns")

# --- 雑音と小さな声（暫定文の抑制の閾値を決める材料） ---
import random

def rms_dbfs_scale(samples, target_dbfs):
    """samplesのRMSがtarget_dbfsになる倍率"""
    rms = (sum(x * x for x in samples) / len(samples)) ** 0.5
    return (32767 * 10 ** (target_dbfs / 20)) / rms

def room_noise(seconds, dbfs, seed):
    """ゆっくりした揺れ（1次の低域通過）の雑音。部屋の空調に近い。seedを固定して毎回同じ値にする"""
    rng = random.Random(seed)
    state, raw = 0.0, []
    for _ in range(RATE * seconds):
        state = 0.85 * state + rng.gauss(0, 1)
        raw.append(state)
    scale = rms_dbfs_scale(raw, dbfs)
    return [max(-32768, min(32767, round(x * scale))) for x in raw]

# 正解が空。声が無いのに暫定文が出ないことを見る
for name, dbfs, seed in (("noise-60", -60, 60), ("noise-50", -50, 50)):
    write_wav(os.path.join(OUT, f"{name}.wav"), RATE, room_noise(15, dbfs, seed))
    open(os.path.join(OUT, f"{name}.txt"), "w").close()

# 小さな声。発話中のRMSを-42dBFSへ下げ、-62dBFSの雑音の上に載せる（普通の声は-25dBFS前後）
QUIET_TEXT = "小さな声で、静かな部屋の隅から話しています。聞こえているでしょうか。"
voice = trim(utterance(0, "f1", QUIET_TEXT, "quiet-voice"))
voice_scale = rms_dbfs_scale(voice, -42)
floor = room_noise(len(voice) // RATE + 3, -62, 62)
mixed = floor[:]
offset = RATE  # 声の前に1秒の雑音だけの区間
for i, x in enumerate(voice):
    mixed[offset + i] = max(-32768, min(32767, mixed[offset + i] + round(x * voice_scale)))
write_wav(os.path.join(OUT, "quiet-voice.wav"), RATE, mixed)
with open(os.path.join(OUT, "quiet-voice.txt"), "w") as f:
    f.write(QUIET_TEXT)
PY

afinfo "$OUT"/conv-*.wav "$OUT"/noise-*.wav "$OUT"/quiet-voice.wav | grep -E '^File:|estimated duration'
