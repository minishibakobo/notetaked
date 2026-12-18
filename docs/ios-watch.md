# iPhone / Watch — 状態と注意

iPhoneとWatchに関わる状態・注意・未確認をここに置く。Mac側の状態と全体は`HANDOFF.md`、使い方とWatchを常用する時の注意は`README.md`。過去の経緯は`git log`にある。

## 構成

- **iPhoneは単独で動く**。Macとの接続（ペアリング・QR・Bonjour）は無い。mic収録・ライブの文字起こし（L0・L1。速報S 1本で、DとL2は無い）・収録後の確定（L3）・話者分離・整形を、iPhoneの中で行う
- **Watchの収録はiPhoneへ送る**。Watchは20秒のAAC小片を`WCSession.transferFile`で送り、止めると終わりの印（最後の小片の番号）を送る。iPhoneは受け取った小片を番号順につなぎ、`<開始時刻>-watch`というiPhoneの収録として保存する（生音声・ライブの層・L3）。MacにはWatchの収録は届かない
- 出力はアプリの`Documents`（「ファイル」appで見える）。収録は`yyyy-MM-dd_HHmmss-iphone`（mic）と`yyyy-MM-dd_HHmmss-watch`（Watch）で、形式はMacと同じ（`<prefix>.live.txt` / `.timed.jsonl` / `.final.md` / `.speakers.json` / `.polished.md` / `.candidates.jsonl`）。生音声は`Application Support/Notetake/capture/<prefix>/`にあり、確定が済んだものは7日で消す（確定し直しができるのは生音声がある間だけ）
- 診断のfile（`watch-status.json`・`watch-obs/`・`relay-trace/`・`volatile-<prefix>.jsonl`）は`Application Support/Notetake/diagnostics/`にあり、「ファイル」appには出ない。取り出す時は`devicectl device copy from --domain-type appDataContainer`で`Library/Application Support/Notetake/diagnostics`を指す。`volatile-<prefix>.jsonl`はiPhoneのmic収録の「各発話の最初の暫定（L0）が出た時刻」（`{"at":epoch ms,"source","chars"}`。本文は持たない。Watch収録は測らない）。話してから最初の文字までを測る元で、30日で消える
- 用語集は「用語集を編集」で1行1語。収録・確定のたびに読み直すので、再起動は要らない

## 配置と署名

- **実機に入っているのは改修前の版**: iPhone 16eは`7b5597f`相当、Apple Watch Series 8は`d9bf139`相当。単独動作・多層・Watchの収録のiPhone保存は、実機にまだ入っていない（実機で動かしていない）
- **今は再署名できない**: 使える署名証明書が無く、入れ直すにはXcodeへのアカウントログインが要る。userはログインしない。無料Personal Teamなので1端末3 appまで、iCloud entitlementも使えない
- **対象機はiPhone 16eだけ**: iPhone 13 Proは`input.spatial`がfalseでFOAの方位経路を実行できないため対象外。`.claude/skills/device/SKILL.md`に書いてあり、scriptsの端末idも16eとWatchだけ
- **シミュレーター**: iOSシミュレーター（`iPhone 17e`）でSpeechは使えない（`SpeechTranscriber.isAvailable`がfalse）。Speechに依存するtestはsimulatorでskipし、Macの`swift test`が同じコードで担保する。watchOSシミュレーターのruntimeは入れていない（ディスクが足りないためuserが決めた）ので、Watch appはiOSのbuildに同梱されてコンパイルされるだけで、動かしていない

## 入れ替えの注意

- 収録中は入れ替えない。userの了承を得てから行う
- **iPhoneはWatchと同じか新しい版にする**。順序はiPhone → Watch（Macは関係しない）
- **iPhoneを更新する前に、旧版のiPhoneを前面にして受け取り箱を空にする**
  - 旧版は新Watchの合図でも背面で起き、背面ではTranscriberを作れず小片を削除しうる
  - 旧版は`kind: obs`のファイルを小片として読んで削除し、Watchは転送成功として自分の側も消すため、記録が全部失われる
  - 更新後は`Documents/watch-inbox`の`failed/`に`.m4a`が入っていないか確かめる
- iPhoneのbuildが「cannot find type」で落ちる時は`make project`（`Apps/Notetake.xcodeproj`を作り直す。生成物でgit管理外）
- 手順は`.claude/skills/device`（`scripts/install.sh iphone` / `install.sh watch`）。実機向けのxcodebuildは`.build/DerivedData-device`を使い、`make verify`と並行させない

## Watchの背面受信

- Watchが小片を閉じるたびに`sendMessage`の合図でiPhoneを起こす
- 手首を下げるとWatchは`isReachable`がfalseになり合図が届かない。iPhoneの「Watch受信モード」（無音再生で背面に生き続ける）を常用する。12時間で自動offになるので、1日1回iPhoneアプリを前面にして入れ直す
- 以前の版（Macへ中継していた）の実機の計測: 受信モードが入っていれば、手首を下げたままでもWatchの発話は約15〜18秒でMacの収録に入った。手首を下げ・ロックのまま約60分録音すると、小片は欠番なく転送された。今の版（iPhoneへ保存）では実機で測っていない
- mic収録と受信モードの両立: mic収録の間も無音再生を止めず、`configuresApplicationAudioSessionToMixWithOthers`でaudio sessionの`.mixWithOthers`をそろえる。実機では未確認
- 通話・Siri・タイマーなどの中断でWatchの収録が止まると、自動では再開しないので手動で開始し直す

## Watchの収録の閉じ方

- 終わりの印の番号までそろったら閉じる（L3へ）。印が無いまま、最後の小片を処理してから30分たったら、そろった分で閉じる。順番待ちの小片や受け取り箱に残る小片がある間は閉じない
- 閉じた後に遅れて届いた小片は、生音声が残っていればその収録へ足して確定し直す。生音声が無ければ、新しいWatchの収録として保存する
- 起動時の回復は、まだ閉じていないWatchの収録を確定の対象から外す（途中までを確定しない）

## 実機で未確認

- **iPhone**: 実機のmic収録（AVCaptureSession → 16kHz変換 → 生音声）、実機のSpeech（S・D）、Foundation Models、FluidAudio、FOAの方位、背面（`UIBackgroundModes: audio`）での収録の継続と電池・発熱、背面受信とmic収録の両立、「ファイル」appから`Documents`が見えること、画面の見た目（ライブ・一覧・詳細・用語集の編集）、区切りの実機での連続性（新旧の文字起こしが一時的に並行する間のメモリ）
- **構造の作り替えの分（iPhone）**: app層の型（`MobileFinalizer`・`WatchRelayCoordinator`・`WatchWakeTaskController`・`WatchListeningController`・`MobilePolisher`）は自動テストが無い。確定の中断からの再開（`MobileFinalizer`）。ライブの音声が`LiveRecordingSession.feed` → `SourceLane`の2段で届くので、音声の取りこぼしが無いこと
- **`BGContinuedProcessingTask`**: 識別子は`io.github.bash0c7.notetake.ios.finalize`（固定）と`....finalize.*`（ワイルドカード）。bundle IDの接頭辞を持たない識別子は規則に合わないため、使っていない。実機でどちらが通るか、実機での継続時間、前面を離れても確定が続くか、システムUIの進み具合の表示、期限切れの取り消しから前面に戻って続きから行くか
- **Watch**: 手首を下げた時の挙動、終わりの印の送信（`transferFile`）とiPhoneが近くに無い間の保持・後での到着、アプリが落ちた後の印の再送、Watch→iPhone（`didReceive` → 受け取り箱 → 取り込み → `final.md`）の通し。watchOSシミュレーターを使っていないので、Watchのコードはコンパイルしただけで、結合テストは`WatchRecordingIngest`（iPhone側の受け口の1つ内側）から
- **構造の作り替えの分（Watch）**: 転送の部品を分けた（`WatchRecorder`・`WatchChunkTransferQueue`・`ChunkTransferLedger`）。確かめること: 小片の転送、失敗した小片の1回だけの再送、終わりの印の送信、`WCSession`が有効になる前に積み残した小片・印が有効になった後に送られること。配線と`WCSession`には自動テストが無い
- 実機のSpeechでWatch小片に対するL1（速報S）の質と、小片がまとめて届いた時に速報Sが追いつくか。L3は影響を受けない
- 以前のWatch継続収録の未確認（R3: 20秒ごとの起こしを1時間 / R4: 背面でSpeechAnalyzerが確定結果を出すか / R6 / R7: 無音再生の1時間・中断からの再開・電池 / R8）、2時間・8時間の連続、中断（通話・Siri・AirPods・アラーム）でWatch行が警告になるまで、ζの1時間あたりの電池（目標3%/時以下。userが着けて測る必要がある）
- 参考値: Watchは約30分で10%減った例がある（画面の点灯を含みうる）。タイマーでWatchの収録が`halted`になり、再開は手動だった

## user決定

- Watchの電池・中断・2時間・8時間の試験は、日頃の利用から問い合わせを受けて進める。userは「いったん区切り。このまま使い続けたい」としている
- 方位の軸校正（issue #2）はしない。iPhoneのFOA方位は4方向に分かれず、校正は不要と判断
- `HKWorkoutSession`は使わない。ヘルスケアの`signal-layer`は破棄（PR #20 close）。個人開発署名のまま
- watchOSシミュレーターのruntimeは入れない（ディスクが足りない）

## 既知の挙動・見送り

- iPhoneにはFusionの再試行タイマーが無い。確定が落ちた時は、次の起動の回復か手動の確定し直しで続きから行く。最初の確定に続く3回の自動の再試行がすべて失敗すると諦める（`FinalizeRetryPolicy`。Macでは1分後・10分後・60分後）
- 小片の書き込みが途中で失敗して試行し直すと、書けていた分の音声が二重になりうる（ディスク満杯などの稀な場合。多くは書き直しの前に巻き戻す）。最初の小片の途中で落ちた場合は、再起動後に書きかけが二重になりうる
- 再起動をまたぐWatchの収録は、同じprefixでライブ処理を開き直す。`timed.jsonl`に`session`行が重複し、`seq`が0から振り直される。ライブの認識の末尾（analyzerの中の未確定分）は落ちると失われるが、生音声は書き込み済みなのでL3が補う
- 破損して`failed/`へ移った小片の番号は届かないままになる。印があっても揃わず、30分で閉じる。閉じた後に届いた小片の確定し直しの頼みは、待つ間にappが落ちると消える（手動の確定し直しでは取り込まれる）
- 確定（L3）が背面で長引く時は、前面に戻る（`didBecomeActive`）か次の起動の回復で続きから行く。受信の背面task（約30秒）は確定を待たない
- `watch-status.json`にはWatchの最後の文字が入る（診断file。logには本文を入れていない）
- `auto_stopped`はiPhoneに出ない（specどおり）
- 1aが受け取り箱に残したsidecar無しの`.m4a`は、新しいiPhoneが`failed/`へ移し7日後に消す
- Watchの`tapQueue`の記録（深さ）は、feedTaskが1秒に1回だけ書く。feedTaskが詰まっている間は記録が飛ぶ。`lagMS`は`depth * bufferMS`の推定値（detailは`est:depth*bufferMS`）
- Watchのobs（記録ファイル）の`transferFinished` / `transferFailed`は、metadataにsession・indexが無いため両方nilで記録される
- WatchObsLogの`resendLeftovers`は、file名からmetadataを復元できない`.jsonl`を送らずdiskに残す
- Watchの`interruptionNotification` / `mediaServicesWereResetNotification`は`init`で1回購読し、解除しない
- 録音を止めた後のdrain中に`ChunkWriter`の書き込みが失敗しても記録されない（`writeFailed`が`currentSessionID == session`で弾く）
- iPhoneの`Recorder`の音量通知の間引きは`Date`で測る（単調な時計ではない）
- Watchのownerを`WCSession.applicationContext`で同期する経路は無い（UserDefaultsのみ）

## 次にやること

- **T-tune**（Watchの小片の長さの計測）は実機計測なので未着手
- userの日頃の利用から、Watchの電池・中断・2時間・8時間の連続の問い合わせを受ける
- iPhone / Watchを入れ直す必要が出た時は、Xcodeへのアカウントログインが要る（userは当面しない決定）。順序と受け取り箱の注意は上の「入れ替えの注意」。入れた後に、上の「実機で未確認」を順に確かめる

## 参照

- 改修の設計: `docs/superpowers/specs/2026-12-11-standalone-multilayer-design.md`（git未追跡）。計測は`docs/eval/2026-12-11-after.md`
- Watch継続収録: `docs/superpowers/specs/2026-10-18-watch-continuous-recording-design.md`、背面受信の方式の根拠は`2026-10-18-watch-relay-research.md`（いずれもgit未追跡）
