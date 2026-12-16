---
name: recordings
description: 収録の成果物（<prefix>.final.md / .timed.jsonl）と生音声、daemonログを読み、機器・source・追記の有無を要約する。実機検証の合否判定に使う
---

# recordings — 収録結果の確認

保存先の既定は`~/Downloads`（設定Windowの「保存先」）。prefixは`YYYY-MM-DD_HHmmss`。iPhoneの収録は`<prefix>-iphone`、Watchの収録は`<prefix>-watch`（どちらもiPhoneの`Documents`にあり、`devicectl device copy from`で取り出してから`inspect.sh <prefix> <取り出したdir>`で読む。Macには届かない）。

- 最新を要約: `scripts/inspect.sh`／指定: `scripts/inspect.sh 2026-09-14_000135 [dir]`
  - final.mdの行は`HH:mm:ss **話者**（場所）: 本文`。場所は`Mac` / `AirPods` / `system` / `iPhone 12時` / `Watch`
  - segの`platform`（mac / ios / watchos）と`source`（mic / system / watch）、`input.name`
  - `speaker_name` recordは命名の記録。収録中の発話には話者が付かない（segに`speaker`が無い）
  - 層: segの`layer`（L1 = 収録中の確定、L3 = 収録後の確定を取り込んだもの。無ければL1）。L2の合成は`revision` record（`segment`のid・`layer`・合成後の`text`・`basis`。合成しなかった理由は`kept` / `keptDetail`。L3の二段目で`kept`の改訂は`text`を持たず、一段目の文のまま。古い収録の`kept_detail: "live"`の文は表示に使わない）。L3の二段目の候補は`<prefix>.candidates.jsonl`
- 文字起こしの遅延の目安: `received_at - end`（`ruby -rjson`で算出）
- 生音声: `scripts/pcm-coverage.py <生音声ディレクトリ> <mic|system> [区間の秒数]`で、壁時計の区間ごとの音声の量と音量を見る。生音声ディレクトリは`$TMPDIR/notetake-capture/<prefix>/`
- 整形結果: `<prefix>.polished.md`（先頭`# yyyy-MM-dd 参加者`、時刻無し）
