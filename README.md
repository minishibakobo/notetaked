# Notetake / notetaked

ツール名（daemon / ツール全体）は`notetaked`、読みは「のたてけでぃー」（ローマ字読み）。語源はnotetake（速記）+ daemonの`d`。

Mac・iPhone・Apple Watchの**端末ごとに完結**して会議音声を文字起こしし、Markdownの議事録にする。音声も文字も端末の外へ送らない（Speech / Foundation Models / FluidAudio）。

- **Mac**: メニューバーappとdaemonで、マイクとシステム音声を文字起こしする
- **iPhone**: 単独で収録・文字起こしする（Macは要らない）。収録はiPhoneの「ファイル」appに残る
- **Apple Watch**: 録音してiPhoneへ送る。iPhoneがWatchの収録を、iPhoneの収録として保存する

Mac・iPhone・Watchの間に接続（ペアリング）は無い。端末ごとに出力のファイルを持つ。

### 文字起こしの層

| 層 | 時期 | 内容 |
|---|---|---|
| L0 | 収録中 | 暫定。確定前の途中結果（画面に暫定として出る） |
| L1 | 収録中 | 確定。`SpeechTranscriber`の確定結果 |
| L2 | 収録中（Macのみ） | 端末上のLLM（Foundation Models）が、`SpeechTranscriber`と`DictationTranscriber`の2つの候補と用語集から作る合成。候補に無い内容は足さない（作りすぎ検査で不採用ならL1のまま） |
| L3 | 収録後 | 収録した生音声の一括の確定。一段目は2系統の認識と話者分離（合成なし）、二段目は合成。話者付きの`final.md`になる。二段目の合成が採用されない行は、一括認識（一段目）の文のまま残す（ライブの文へは倒さない） |

iPhone・Watchのライブは速報S（`SpeechTranscriber`の`.fastResults`）1本で、L0とL1だけ（D・L2は行わない）。最終版は停止後のL3が生音声から作り直す。実機では未検証。

用語集（固有名詞・社内用語）はLLMの合成だけに効く。`contextualStrings`はja-JPで効かない。用語集は、設定の1行1語の一覧と、ownerの名前と、その端末の過去の収録の話者名から作る。Macは設定Window、iPhoneは「用語集を編集」で編集する。

## 構成

| 部品 | 場所 | 役割 |
|---|---|---|
| `notetaked` | `Sources/notetaked` | Macのdaemon（CLI）。`capture-daemon`でマイクとsystem音声を生音声として書き、`serve`で収録の開始・停止・区切り、ライブの文字起こし（L0〜L2）、収録後の確定（L3）、`final.md`の生成を行う（serveの制御は`ServeSession`、確定の子processは`FinalizeQueue`）。ほかに`polish`（Foundation Modelsで`<prefix>.polished.md`を作る）、`render`（`<prefix>.timed.jsonl`から`final.md`を作り直す）、`transcribe`（音声ファイル1本の文字起こし）、`finalize`（生音声ディレクトリを一括で文字起こしと話者分離。serveが内部で呼ぶ）、`eval`（層ごとのCERと話者分離のDERを測る） |
| `NotetakeCore` | `Sources/NotetakeCore` | 端末に依存しない純ロジック（Watchもlinkする。Speech・Foundation Models・FluidAudioは入れない）。生音声の形式と時刻の基準点 / Segment / Reconciler / 合成の作りすぎ検査 / 収録後の確定の規則（順番待ち・再試行・失敗の数え方）/ Watchの小片の転送の規則と収録の組み立てなど。実行（Task・process・`WCSession`）は持たない |
| `NotetakeEngine` | `Sources/NotetakeEngine` | MacとiPhoneで共通のエンジン。Speech・Foundation Models・FluidAudioを使う。dirは`Recognition`（認識）/ `Diarization`（話者分離）/ `Fusion`（合成）/ `Live`（ライブの収録）/ `Finalize`（確定の段取り）/ `Polish`（整形）/ `Watch`（Watchの小片の取り込み）。ライブの1収録は`LiveRecordingSession`、1 sourceの認識は`SourceLane`、合成の入口は`FusionService`、収録後の確定の手順は`StandaloneFinalizer`（一段目の取り込み`FirstStageCommit`、二段目`StageTwoRunner`） |
| Notetake.app | `Apps/Notetake` | メニューバーapp。capture-daemonとserveを子processとして起動・監視・再起動・終了し、メニューにsourceごとの取り込みの状態を出す。ライブパネル（本文・操作ボタン・入力デバイス選択）、設定Window（保存先・名前・用語集）、「収録の話者」windowを持つ。serveの起動・再起動・見張りは`ServeSupervisor` |
| NotetakeMobile | `Apps/NotetakeMobile` | iPhone app。単独で収録し、ライブ（速報S 1本）と収録後の確定（L3）・話者分離・整形をiPhoneの中で行う（iPhone 16eは空間音声FOAで方位付き）。収録の一覧・詳細・話者の名前付け・人数を指定した確定し直し・用語集の編集がある。Watchの小片を受け取り、Watchの収録として保存する。`MobileModel`が束ね役で、確定は`MobileFinalizer`、Watchの受け取りは`WatchRelayCoordinator`が持つ |
| NotetakeWatch | `Apps/NotetakeWatch` | Watch app。手首を下げても録れ続け、20秒のAAC小片を`WCSession.transferFile`でiPhoneへ送り、小片ごとに`sendMessage`の合図でiPhoneを起こす。止めると終わりの印（最後の小片の番号）を送る。表示は最小（色の点と1行と触覚）。録音は`WatchRecorder`、転送は`WatchChunkTransferQueue`（規則はCoreの`ChunkTransferLedger`） |

出力: `<prefix>.live.txt` / `.timed.jsonl`（全record。発話の改訂の履歴を含む）/ `.final.md`（`HH:mm:ss **話者**（場所）: 本文`）/ `.speakers.json`（話者ごとの名前と発話秒数）/ `.polished.md` / `.candidates.jsonl`（L3の二段目の候補）。形式はMacとiPhoneで同じ。収録中の発話には話者を付けず、micは自分の名前、systemは「リモート」と表示する。収録の停止または区切りの後に、その収録の生音声全体を一括で文字起こしと話者分離（L3）し、話者付きの`.final.md`と`.speakers.json`を書く。話者の名前は付けられ、人数を指定して確定し直せる（Macはメニューの「収録の話者」window、iPhoneは収録の詳細）。

- **Mac**: 保存先は設定Windowの「保存先」（未設定の間は収録を始められない）。生音声は`$TMPDIR/notetake-capture/<prefix>/`（`<source>.pcm`は16kHz monoのFloat32、`<source>.meta.jsonl`は時刻の基準点と入力機器、`session.json`）に置き、削除はOSに任せる
- **iPhone**: 出力はアプリの`Documents`（「ファイル」appで見える）。収録の名前は`yyyy-MM-dd_HHmmss-iphone`、Watchの収録は`-watch`が付く。生音声は`Application Support/Notetake/capture/<prefix>/`にあり、確定が済んだものは7日で消す。確定し直しができるのは、生音声がある間だけ

## 必要なもの

- macOS 26.0以降（Apple Silicon、Apple Intelligence有効なMacで`polish`が動く）、Xcode、xcodegen
- 初回はネット: `swift package --disable-keychain --disable-netrc resolve`（FluidAudioのbinaryTarget）、ja-JP音声モデル
- mac appとdaemonの署名: 新しいMacでは最初に`scripts/create-local-signing-identity.sh`で自己署名identity「Notetake Local Signing」を作る（パスワードのダイアログが出る）
- iPhone（iOS 26.0以降）/ Watch（watchOS 26.0以降）は実機で使う。iOSシミュレーターではSpeechが使えない。署名は`Apps/project.yml`のAutomatic + Teamで、Xcodeへのアカウントログインが要る

## ビルドと検証

```bash
make verify   # 検証ゲート: swift build（警告ゼロ）→ swift test → make app → iOS（Watch app同梱）のコンパイル → iOSシミュレーターで`NotetakeEngineTests` → iPhone appのシミュレーターbuild。最終行 verify: OK
make test     # Swiftの全テスト
make daemon   # .build/release/notetakedをリリースビルドして「Notetake Local Signing」で署名（identityが無ければ失敗）
make project  # Apps/Notetake.xcodeprojをxcodegenで生成
make app      # daemon同梱のNotetake.appをビルドし、「Notetake Local Signing」で署名
make install-app  # /Applications/Notetake.appへ配置し、旧appを終了して新appを起動・正常性確認
make register-login-item # install-app後、ログイン時起動がenabled, allowedで登録されたことを検証
make clean    # .buildと生成済みXcodeプロジェクトを削除
```

`make register-login-item`はログイン時起動を有効にしたい時の決定論的な入口である。配置済みappを再ビルドして置き換え、旧インスタンスを終了してから新しいappを起動する。app起動時の`SMAppService`登録後、`sfltool dumpbtm`で`io.github.bash0c7.notetake`が`enabled, allowed`であることまで確認する。失敗時は非0で終了する。`make install-app`も同じ再配置・再起動・起動正常性確認を行うが、ログイン時起動の登録状態まで必須にする時は前者を使う。

初めて録音する時、または署名が変わった後はmacOSがマイク／システム音声へのアクセス許可を表示することがある。Notetake.appに許可する。

実機: `xcodebuild -scheme NotetakeMobile|NotetakeWatch -destination 'id=<udid>' -allowProvisioningUpdates build` → `xcrun devicectl device install app --device <udid> <app>`（`.claude/skills/device`）。

## 使い方

1. `make install-app`で配置して起動する（手で起動し直す時は`open /Applications/Notetake.app`。binary直起動はUIが壊れる）。設定Windowで保存先・自分の名前（既定「私」）・自動で区切る間隔（時間、既定24、0で区切らない）を決める
2. メニューの「収録開始」「収録停止」「収録を区切る」「直前の収録を整形」、ライブパネルの「セッション開始」「セッション終了」「区切る」「整形」で操作する（区切るとprefixを切り替える。整形は直前の収録を`polish`する）。メニューにsourceごとの取り込みの状態（取り込み中 / 再開待ち / 停止）が出る。画面を介さずに操作するには`notetaked ctl <start|stop|rotate|panel|status>`（appのUnix domain socketへ送る。`status`は状態ファイルを読むだけ）。system音声が止まると、capture-daemonがScreenCaptureKitのstreamを5秒ごとに作り直す。
3. iPhone: Notetakeで収録を開始・停止・区切る。停止・区切りの後、iPhoneの中で確定（L3の一段目と二段目）・話者分離が進み、収録の一覧に状態が出る。収録を選ぶと`final.md`の表示・共有、話者の名前付け、人数を指定した確定し直し、整形ができる。用語集は「用語集を編集」。確定の途中でappが背面へ行っても`BGContinuedProcessingTask`で続ける（実機では未確認。続けられなければ前面に戻るか次の起動で続きから行う）
4. Watch: Notetakeで「開始」。小片がiPhoneへ送られ、iPhoneが`<開始時刻>-watch`の収録として保存し、終わりの印がそろったら確定する。常用する時の注意は下の「Watchを常用する時の注意」

CLI単体: `.build/release/notetaked capture-daemon`を起動しておき、`.build/release/notetaked serve --output <dir> --owner <名前> --source both`（`--source`は`mic` / `system` / `both`で既定`mic`。ほかに`--locale`（既定`ja-JP`）、`--start`、`--input-device <UID>`、`--glossary <path>`）。stdinに`{"cmd":"start"|"stop"|"rotate"|"rename_speaker"|"merge_speakers"|"refinalize"|"quit"}`を送り、stdoutに`status` / `utterance` / `volatile` / `error` / `resolved` / `log` / `input_reset` / `finalize_state` / `finalized`イベントが出る。serveは`capture-desired.json`でcapture-daemonへ取り込みを指示する。

計測: `.build/release/notetaked eval <wav...>`（層ごとのCERと結果が届くまでの時間。`--glossary <path>`で用語集を渡す。`--repeat N`で層ごとの平均・最小・最大。`.rttm`があれば話者分離のDERと人数。`--diarize-variant`のkeyは`DiarizationVariant`のdocを参照）。値は`docs/eval/2026-12-11-after.md`と`docs/eval/2026-12-14-quality-gaps.md`。

## Watchを常用する時の注意

- **iPhoneの「Watch受信モード」を入にしておく**。手首を下げたWatchは`isReachable`がfalseになり、合図だけでは背面のiPhoneを起こせない。受信モードはiPhoneが無音を再生して背面に生き続ける。**12時間で自動的に切れる**ので、1日1回、iPhoneアプリを前面にして入れ直す。切れると、手首を下げている間の小片はiPhoneの受け取り箱に溜まり、アプリを前面にするまで処理されない
- **中断で止まったら、Watchで開始し直す**。タイマー・通話・Siri・アラームなどの中断でWatchの収録が止まっても、自動では再開しない。止まったことは、Watchの通知と、iPhoneのWatch行の色に出る
- **iPhoneのmic収録とWatchの受信を両立させる**（受信モードの無音再生はmic収録中も続ける）。実機では未確認
- **Watchの収録はiPhoneにだけ残る**（Macには届かない）。Watchを止めると終わりの印が届き、番号がそろったら確定する。印が届かなければ、最後の小片から30分で、そろった分を確定する
- **電池は未測定**。Watchで約30分に10%減った例がある（画面の点灯を含みうる）。iPhone・Watchの減りは、日頃の利用の中で見る
- **版を揃える**: iPhoneはWatchと同じか新しい版にする。iPhoneのbuildが「cannot find type」で落ちる時は、`make project`で`Apps/Notetake.xcodeproj`を作り直す（新しいfileが入っていない）

## 既知の制限

- **合成（L2・L3二段目）の作りすぎ検査には限界がある**。「アクター」を「アクティ」にするような、候補どうしの間違った選択は防げない。ほかの限界は`HANDOFF.md`の「既知の制限」
- 人の声での話者分離の効果は未確認（合成音声で評価した）。同じ人が複数の話者に分かれたら、人数を指定して確定し直す
- 内蔵マイク+スピーカーで`--source both`収録すると、スピーカーの音をマイクが拾ってしまい、system音声とほぼ同じ内容がmic側にも別発話として二重に載ることがある（同一Mac上のmic/system segは統合しない設計のため）。アプリ内`polish`もこの重複はそのまま残す（要約しない設計のため）。回避策: ヘッドホン（AirPods等）をマイクにする、または`final.md`を外部の汎用AI（ChatGPT/Claude等）へ渡して整形してもらう。詳細は`HANDOFF.md`

## ドキュメント

- `HANDOFF.md`: 現在の状態・環境の注意・実機で未確認・次にやること（作業はここから）
- `docs/ios-watch.md`: iPhone / Watchの状態・注意・未確認
- `docs/eval/2026-12-11-after.md`: 改修前と改修後の計測（`baseline` / `spike` / `diarization` / `after-mac`も同じdir）
- `docs/eval/2026-12-14-quality-gaps.md`: 品質の3件（L3をL2より悪くしない・無音のL0を出さない・話者分離の過統合）の改修前後の計測と、採らなかった案。先頭の「まとめ」が最新
- `docs/superpowers/specs/2026-10-03-batch-finalize-redesign-design.md`: 確定処理（収録後の一括の文字起こしと話者分離）の設計。他のspec / planは`docs/superpowers/`
- `.claude/skills/`: `verify`（検証ゲート）/ `mac-app`（appの起動・メニュー・設定の自動操作）/ `device`（iPhone / Watchのインストール・起動・crash log）/ `recordings`（収録結果と生音声の確認）/ `daemon-realtest`（capture-daemonとserveのCLIでの実機検証）
- 課題: GitHub issues
