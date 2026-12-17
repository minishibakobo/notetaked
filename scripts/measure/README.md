# scripts/measure

文字起こしの品質を、実音声に対する人の正解で測る物差し。今までのevalは合成音声のfixtureで、実音声で起きる欠けを捉えられなかった。ここでは実収録から75秒ほどを切り出し、userが聞き取って直した文字に対して、認識器や層の出力を採点する。

言語はRuby 4.0、標準ライブラリだけ。gemは使わない。

```
ruby scripts/measure/test/run.rb   # 全テスト
```

## 流れ

1. `cut.rb`で収録から区間を切り、WAVにする(認識器に流す入力)。同時に区間先頭のepoch msを控える。
2. userがその区間を聞いて、正解を`.txt`に書く。
3. 認識器の出力を`.txt`か`.tsv`にして、`score.rb`で採点する。

## 正解の書き方

- 1行1発話。
- 行頭に話者ラベル`[A] `を任意で付ける(全角の`［Ａ］`も読む)。ラベル名は何でもよい。採点では正解と仮説のラベル名が違ってよい(後述)。
- 空行と`#`で始まる行は無視する。先頭のBOMは無視する。
- 聞き取れない所は`#`コメントにせず、`〓`を1字書く。`〓`は採点で正解からも仮説からも除かず、そのまま1字として数える。聞き取れない所を丸ごと除くと、欠けを見逃すため。

```
# 抜粋1
[A] 今日は晴れです
[B] そうですね〓〓
```

## cut.rb

```
ruby scripts/measure/cut.rb <収録dir> <source> <開始秒> <長さ秒> <出力.wav>
```

- `<収録dir>/<source>.pcm`(16kHz・float32・mono・ヘッダなし・little endian)から区間を切り、16kHz・16bit PCM・monoのWAVで書く。±1を超える値は飽和させる(32767倍で丸める。-1.0は-32767)。
- `<source>.meta.jsonl`の最初の`{"t":"anchor","ms":...,"sample":0}`の行から、切った区間の先頭のepoch msを標準出力に1行で出す。1行目が`state`(retrying等)でも、anchorが2行目以降にあればそれを使う。anchorが1行も無ければ失敗する。`timed.jsonl`の時刻と突き合わせるのに使う。
- 開始が終端以降なら失敗する(終了コード1)。区間が終端をまたぐ時は、あるぶんだけ書いて標準エラーに知らせる。

## score.rb

```
ruby scripts/measure/score.rb --ref <正解.txt> --hyp <仮説.txt|仮説.tsv> [--json]
```

仮説は拡張子で見分ける。

- `.txt`: 正解と同じ形式。
- `.tsv`: 認識器の記録。タブ区切りで列は`kind`(`final`/`volatile`/`forced`)、`received_ms`(流し始めからの到着ms)、`start_ms`、`end_ms`(音声上の範囲、区間先頭から)、`speaker`(空可)、`text`。見出し行(`kind`で始まる行)があってもよい。`#`で始まる行は読み飛ばす。`forced`は入力を打ち切った後の`finish()`で出た確定で、認識した語なので採点の文字には`final`と一緒に入れる(除くと欠けに数えてしまう)。文字は`final`と`forced`の行を`start_ms`順につなぐ。遅れの統計(下の2項目)には`forced`を入れない(終了処理の時刻で、発話中の遅れではないため)。先頭の`# feed=fast`は、到着を待たずに流した記録(`notetaked bench --fast-feed`)の印。この印があると遅れは出さず(JSONでは2項目が`null`、`delay_disabled`が`"fast-feed"`)、標準出力に「遅れは無効（fast-feed）」と1行出す。

### 正規化

NFKCにしてから、空白(`\p{Z}`と`\s`)・句読点(`\p{P}`)・記号(`\p{S}`)を除く。`〓`は残す。長音`ー`は文字(`\p{Lm}`)なので残る。大文字小文字は寄せない。

### 出力(数値だけで、本文は出さない)

| 項目 | JSONのkey | 意味 |
|---|---|---|
| ref字数 / hyp字数 | `ref_chars` / `hyp_chars` | 正規化後の字数 |
| 欠け | `deletions` | 正解にあって仮説に無い字 |
| 余分 | `insertions` | 仮説だけにある字 |
| 置換 | `substitutions` | 別の字になった数 |
| CER | `cer` | (欠け+余分+置換)/ref字数。ref字数が0なら出さない |
| 10字以上の欠けの塊 | `long_gap_blocks` / `long_gap_chars` | 連続した欠けのうち10字以上のものの数と字数。ライブの欠けは塊で起きるため別に出す |
| finalの遅れ | `final_delay_ms` | `.tsv`の時だけ(`forced`と`# feed=fast`は除く)。各finalの`received_ms - end_ms`の中央値・p90(最近順位法)・最大 |
| 暫定の初回表示の遅れ | `first_volatile_delay_ms` | `.tsv`の時だけ。各finalについて、そのfinalの到着以前に届き、かつ`end_ms > final.start_ms`を満たすvolatileのうち最も早く届いたものを選び、`received_ms - final.start_ms`の中央値・最大・件数。該当するvolatileが無いfinalは数えない |
| 話者誤り率 | `speaker_error_rate` | 正解と仮説の両方に話者がある時だけ。後述 |

編集距離は文字単位のDPで、バックトレースの引き分けでは欠けを最優先し、次に一致・置換、最後に余分を選ぶ。欠けの内側の字が仮説の隣の字と偶然同じでも欠けが割れないようにするため(D/I/Sの合計は変わらない)。2000字×2000字まで数秒で終わる。

### 話者誤り率

編集で一致した文字ごとに(正解の話者, 仮説の話者)を数える。正解の話者ごとに、最も多く重なった仮説の話者へ貪欲に写す(同じ仮説の話者へは2人以上写さない)。写像と違う仮説の話者になった文字の割合が誤り率。ラベル名が違っても、対応が取れていれば0になる。仮説の話者が少なくて写せない正解の話者の文字は、すべて誤りに数える。欠けた文字・余分な文字・置換された文字は、話者の判定に使わない。

## 人手なしの物差し（合成音声を劣化させる）

userの書き起こしなしで、絶対の誤り率を測る。正解の文が分かる合成音声を、残響・距離・雑音・内蔵マイクの帯域で劣化させ、認識器に流して採点する。合成音声そのままでは実音声の欠けが出ないため、劣化の段階を振って、実収録の抜粋で見えた欠けが再現される段階を探す。外部からの取得は無く、標準のmacOSとAccelerate・AVFoundationだけで動く。`say`は必ず`-o`で、音は鳴らさない。

```
scripts/measure/make-synthetic.sh [出力dir]     # 素材と劣化版を作る
scripts/measure/run-synthetic.sh [出力dir]      # 認識器へ流して採点し、scores.tsvを作る
swift scripts/measure/degrade.swift --self-test # 純計算の確認
```

出力dirの既定は`.superpowers/sdd/2026-12-16-measure/synthetic/`（git管理外）。

### degrade.swift

```
swift scripts/measure/degrade.swift <in.wav> <out.wav> --rt60 <秒> --distance-db <dB> --noise <none|babble|fan> --snr <dB> [--seed N] [--laptop]
```

次の順に処理し、16kHz・16bit・monoのWAVで書く。

1. 入力を16kHz monoで読む。
2. 残響: 直接音1本と、RT60で-60dBになる指数減衰の白色雑音の尾（長さはRT60の1.2倍）を畳み込む。`--rt60 0`なら残響なし。尾のエネルギーは距離0dBで直接音の-6dB。
3. 距離: `--distance-db`だけ直接音を尾に対して下げ、全体の音量も同じだけ下げる。
4. 雑音: `fan`は低域寄りの定常雑音、`babble`は無関係な5人の声を重ねたもの。声の区間のRMSに対して`--snr`で混ぜる。`babble/*.wav`が無ければ`say -o`で作って置く。この環境の日本語の声は同じ音声しか出さないため、声の高さ・話速・再標本化で5人に変える。
5. `--laptop`: 100Hz以下と7kHz以上を落とす（内蔵マイクの帯域）。
6. ±1でクリップする。

同じ`--seed`なら同じ出力になる。`--self-test`は残響の減衰（-60dB）・畳み込み・SNR（±0.5dB）・帯域・クリップ・WAVの読み書きを確かめ、`ruby scripts/measure/test/run.rb`から呼ばれる。

### 素材と段階

素材は`docs/eval/read-aloud/ref.txt`の本文（`#`行と空行を除く）。

- `read-kyoko`: Kyokoで全文を読む。正解は`read-kyoko.ref.txt`（本文の行そのまま）。
- `meeting4`: 各行を4人（A〜D）へ順に割り当て、行の間に0.3〜1.2秒（seed固定）の間を入れる。正解は`meeting4.ref.txt`（`[A] 文`形式）と、話者区間の`meeting4.rttm`。声の名前はKyoko・Eddy・Flo・Reedだが、同じ音声しか出ないため、話者ごとに声の高さ・話速・再標本化の比を変えている。

各素材に`<素材>__<段階>.wav`を作る。

| 段階 | rt60 | distance | 雑音 | snr | laptop |
|---|---|---|---|---|---|
| clean | - | - | - | - | - |
| near | 0.3 | 0 | fan | 25 | あり |
| room | 0.6 | 6 | fan | 15 | あり |
| far | 0.6 | 14 | babble | 10 | あり |
| far-hard | 0.9 | 20 | babble | 5 | あり |

### run-synthetic.sh

各`<素材>__<段階>.wav`を`.build/release/notetaked bench`で、`s-fast,s-precise`（実時間）と`s-batch`（`--fast-feed`）へ流し、`score.rb --json`で正解に対して採点する。直列に流す。結果は`<dir>/scores.tsv`（列: 素材 段階 engine CER 欠け 余分 置換 長い欠けの字数 確定の遅れ中央値 初回表示中央値。値が無い所は`-`。`s-batch`は`--fast-feed`なので遅れの2列が`-`）。benchの生の記録は`<dir>/runs/`に残る。話者の採点は、benchが話者を出さないため今はしない（話者分離を入れる時に`meeting4.rttm`を使う）。

## 限界

- `notetaked bench`の`sf-ondevice`（端末内の旧来の音声認識）は字の票としてだけ読む。partialはrequestの始まりからの累積で、finalはrequestを閉じた時（40〜50秒ごと）にしか出ないため、確定の遅れ・初回表示の遅れは他のengineと並べて比べられない。
- 漢数字と算用数字の揺れ(`三人`と`3人`)は直さない。直すと別の誤りを隠すため。揺れは置換として数える。
- 正解は人の聞き取りで、それ自体に誤りや揺れがある。表記の揺れ(送り仮名、同音異字)も置換に数える。CERの絶対値より、同じ正解に対する改修の前後の差で読む。
- 1抜粋は75秒・約500字を想定している。短い抜粋ではCERの1字の重みが大きい。
- 話者誤り率は、一致した文字だけで測る。話者の割り当てが合っていても、欠けた発話の話者は測れない。
