# HANDOFF — Notetake / notetaked

過去の経緯は`git log`にある。このファイルは現在の状態だけを書く。全体像と使い方は`README.md`（Watchを常用する時の注意もそこ）。iPhone / Watchの状態と注意は`docs/ios-watch.md`。

## 現在の状態

### 構成: 端末ごとに完結する

- **Mac・iPhone・Watchは接続しない**。Mac↔iPhoneの連携（ペアリング・QR・Bonjour + TLS PSK・`peer` / `peer_seg` / `watch_status`・`orphans.jsonl`）は削除した
- **Mac**: メニューバーapp + `capture-daemon` + `serve`。マイクとsystem音声を文字起こしする
- **iPhone**: 単独で動く。mic収録・ライブ（速報S 1本。L0・L1）・収録後の確定（L3）・話者分離・整形をiPhoneの中で行い、出力を`Documents`（「ファイル」app）に置く。Watchの小片を受け取る
- **Watch**: 録音して20秒の小片をiPhoneへ送り、止めると終わりの印を送る。iPhoneがWatchの収録を`<開始時刻>-watch`というiPhoneの収録として保存する。Macへは届かない
- `NotetakeEngine`（Speech・Foundation Models・FluidAudio）をMacとiPhoneで共有する。`NotetakeCore`はWatchもlinkするので、Speech・Foundation Models・FluidAudioをimportしない

### コードの構造（どこに何があるか）

| モジュール | 役目 | 場所 |
|---|---|---|
| `NotetakeCore` | 端末に依存しない純ロジック（Watchもlinkする。Speech・Foundation Models・FluidAudioをimportしない）。状態の判定・規則・形式。実行（Task・process・WCSession）は持たない | `Sources/NotetakeCore` |
| `NotetakeEngine` | Speech・Foundation Models・FluidAudioを使う、MacとiPhone共通の実行部 | `Sources/NotetakeEngine` |
| `notetaked` | Macのdaemon（CLI）。`serve`・`capture-daemon`・`finalize`・`polish`・`eval`など | `Sources/notetaked` |
| Apps | Notetake（Mac）・NotetakeMobile（iPhone）・NotetakeWatch（Watch）。画面と、OSの口（WCSession・`BGContinuedProcessingTask`・メニューバー）の配線 | `Apps/` |

`NotetakeEngine`のdir: `Recognition`（S・Dのライブ / 一括の認識）/ `Diarization`（話者分離）/ `Fusion`（合成）/ `Live`（ライブの収録）/ `Finalize`（収録後の確定の段取り）/ `Polish`（整形）/ `Watch`（Watchの小片の取り込み）。

主な部品:

- **ライブの収録**: `LiveRecordingSession`（1収録。archive・Reconciler・seq・session/deviceの記録・出来事の列。MacとiPhoneで共通）と`SourceLane`（1 sourceの認識と時刻。音声の入り方が2つ: `push`はiPhoneのように`feed`で渡す、`tail`はMacのように生音声ファイルの末尾を読む）。`Engine/Live`
- **合成**: `FusionService`（端末ごとに1つ。modelの提供・`FusionGate`・ライブの待ち行列を持つ入口。Macはserveの寿命で1つ、iPhoneはapp全体で1つ）。`Engine/Fusion`。作りすぎ検査などの規則は`Core/Fusion`
- **収録後の確定**: 一段目の取り込みは`FirstStageCommit`、二段目は`StageTwoRunner`、手順は`StandaloneFinalizer`（`Engine/Finalize`）。順番待ち・再試行・失敗の数え方の規則は`Core/Finalize`の`FinalizeJobQueue`・`FinalizeFailurePolicy`・`FinalizeOutcomePolicy`・`RefinalizeMarker`・`RawAudioPruner`で、MacとiPhoneが同じものを通る。確定の再試行・諦めの表示は`FinalizeOutcomePolicy.retrying` / `.gaveUp`が組み、MacとiPhoneで同じ
- **Mac**:
  - `notetaked`（`Sources/notetaked/Pipeline`）: `ServeSession`（serveの制御。収録の開始・停止・区切り・resumeの順序と、各操作の結果をどのエラーのkeyで伝え・解消するか（`fail`・`recovered`）の送りを持つ）。順序の外の仕事は持ち物の型へ分けた。`CaptureStateLink`（capture-daemonへの望む状態の書き直しと実状態の監視）、`FinalizedRecordingCommands`（確定済みの収録への話者の編集・確定し直し）。外との口は`ServeDependencies`（`ServeEventSink`・`CaptureStateFiles`・`ServeLiveRecording`・`ServeLiveFactory` / `ServeLiveLanes`のprotocolと、取り込むsourceの指定`ServeSourceOption`。sourceは`ServeSession`だけが持ち、laneの作成へは引数で渡す）に出し、テストでは偽物へ差し替える
  - `FinalizeQueue`（確定の子processの管理。`Sources/notetaked/Finalize`）
  - Mac app（`Apps/Notetake`）: `ServeSupervisor`（appがserveを起動・再起動する）、`ServeHealthWatch`（心拍とcapture-daemonの見張り）、`OrphanServeReaper`（孤児serveの`SIGKILL`）。`AppModel`は束ね役で、エラーは`AppErrorModel`、ライブインジケーターの実データは`LiveIndicatorModel`、ライブ表示は`LiveDisplayModel`、用語集は`GlossaryModel`、直前の収録の整形（対象のprefixと実行中の旗）は`PolishModel`が持つ
  - Core: serveの監督の判断は`ServeExitPolicy`（終了時・孤児の選別）・`ServeHealthPolicy`（スリープ復帰の猶予・ハング）・`ServeRestartPolicy`（再起動の間隔）。新しい収録のprefixの割り当て（直前より戻さない・同じ秒は1秒ずらす）は`RecordingPrefixAllocator`。`LiveDisplay.apply`は`Applied`（結果と、変わった部分`Changes`）を返し、`LiveDisplayModel`は変わった方にだけ代入する
- **iPhone**: `MobileModel`が束ね役。確定は`MobileFinalizer`、Watchの受け取りは`WatchRelayCoordinator`・`WatchWakeTaskController`・`WatchListeningController`、整形は`MobilePolisher`（すべて`Apps/NotetakeMobile`）。表示の組み立て（`LiveDisplay`）はMacと共通で`Core/Reconcile`
- **Watch**: `WatchRecorder`（録音と小片の切り出し）・`WatchChunkTransferQueue`（`WCSession`への転送。転送の規則は`Core/Watch`の`ChunkTransferLedger`）・`WatchWakeSender`（iPhoneを起こす合図）・`ChunkWriter`（`Apps/NotetakeWatch`）

構造の作り替えで変わった振る舞い（これ以外は変えていない）:

- **Macのライブの停止が`finish`になった**。最後の数秒の発話が出る。停止の指示（capture-daemonへの停止）と`.status`は先に出し、`finish`（最大約5秒）と収録を閉じる処理は裏で行う
- **Macの合成の待ち行列がserveの寿命で1つになった**。区切り（`rotate`）の後も、合成の文脈が続く
- **確定の試行回数を、MacでもiPhoneでも、認識の開始前に数える**（`FinalizeFailurePolicy.begin`）。途中で落ちても1回に数える
- **手動の確定し直しは、試行回数を0に戻す**。自動の再試行を使い切った収録でも、確定し直しの1回の失敗で諦めにならない

### 層（L0〜L3）

| 層 | 内容 |
|---|---|
| L0 | 暫定。Macは速報S（`SpeechTranscriber`の`.fastResults`）の確定の並びと暫定（確定Sに覆われた所から並びを外す。確定Sが動いている間はDの暫定を出さない）。Macで確定Sが降格した後は、速報Sの暫定結果と`DictationTranscriber`の暫定結果。iPhone・Watchは速報S（`SpeechTranscriber`の`[.volatileResults, .fastResults]`）1本の暫定結果だけで、Dは使わない。最初の文字までが約0.5〜1.7秒（Macの値。小さい声のquiet-voiceが約1.7秒。改修前は約11.5秒）。iPhone・Watchの実機の値は未検証。暫定文の時間範囲に重なる小片の音量（`AudioLevel.dbfs`）の最大が-70 dBFS以下なら出さない（`LiveLayerState.volatile`。音量を測れない時は出す。一度出した発話は静かになっても消さない。L1・合成の入力・Dの副候補は変えない） |
| L1 | 確定。Macは確定S（`SpeechTranscriber`の`[.volatileResults]`、`.fastResults`なし）の確定で、速報Sより約4.6秒（最大約11秒）遅れて出る。確定Sが始められない・終わる・20秒以上の遅れが30秒続く・速報の確定を25秒覆わない時は、その収録の間は速報Sの確定へ降格する（一方通行、logにだけ出る）。iPhone・Watchは速報Sの確定（確定Sなし）。時刻の正は`audioTimeRange` |
| L2 | Macのライブだけ。iPhone・Watchのライブでは行わない（`LiveRecordingSession.Configuration.liveFusion`を`false`にして開く）。端末上のLLM（Foundation Models、`.permissiveContentTransformations`）がS・Dの候補と用語集と直前の確定発話（合成後の文、最大5件）から作る合成。`FabricationGuard`（作りすぎ・削りすぎ検査）で不採用ならL1のまま。LLMの待ち行列は端末ごとに1本・直列・未処理の上限3（超えたら古いものから諦めL1）。mic収録の要求を優先する |
| L3 | 収録後の確定。一段目は生音声全体の2系統の認識と話者分離（合成なし）、二段目はその候補の合成。MacもiPhoneも、停止・区切りの後に始まる。二段目の候補は`<prefix>.candidates.jsonl`。二段目の合成が採用されない行は、一括認識（一段目）の文のまま残す（下） |

- 発話の改訂は`timed.jsonl`の`revision` recordに残る（`layer`・合成後の`text`・`basis`・合成しなかった理由の`kept` / `keptDetail`）。Segmentの`layer`は既定L1で、取り込んだL3の確定はL3
- **L3は倒し先を持たない（二段目の合成が採用されない時は一括認識の文のまま）**: `StageTwoRunner`は不採用（`.kept`）の行にL3の改訂を書くが、文は持たせず（`text`はnil）、理由の`kept`だけを残す。`kept_detail`は`failed`のmodelの説明だけで、旧版が書いた`"live"`は読むだけ（`Reconciler`は`kept`のある改訂の文を使わないので、古い収録も一段目のまま表示する）。ライブの文へ倒す案は、ライブが`.fastResults`で欠けた文を最終へ持ち込んだので外した（実収録で、不採用225行のうち倒し先146行が欠けを持ち込んだ）。`docs/eval/2026-12-14-quality-gaps.md`の倒し先の記述は、その時点の記録
- **一括認識のDの組み方**（`DualBatchRecognizer.pair`）: 複数のSの句にまたがるDの句は、Dのrunを、runの時間の大半が入るSの句ごとに切り、各句に自分のrunだけの副候補を付ける。runが使えない時は、Dの8割以上が1つのSの句に収まる時だけ組にする。ライブの組（`CandidateAligner`の既定）は変えていない
- **`timed.jsonl`の`seg`の任意の`runs`**: ライブのL1の`seg`に、`[{"text","start","end"}]`（壁時計のepoch ms）を持たせうる。値が無い時（旧形式・確定版・Speechがrunを返さない・1つでも壁時計に直せないrun）はkeyごと書かない。`SourceLane`が書く（Mac・iPhone・Watchで同じ経路）。容量の見積もりは約0.5〜0.8MB/時間（実測ではない）
- iPhone・Watchのライブは、mic収録もWatch収録も、速報S 1本・Dなし・確定Sなし・ライブの合成なしで固定する（`MobileLiveSessionFactory.open`が`.single`・`precise: false`・`liveFusion: false`で開く）。L1は速報Sの確定で、`timed.jsonl`・`final.md`の元になる。Watchの小片が溜まっていても同じ1系統で、降格の分岐は無い。ライブの欠けは停止後のL3が埋める。Dの資材と合成のmodelはL3のために`prepare`が用意を続ける。L3は常に2系統（`.dual`）で、二段目の合成も行う
- Apple Intelligenceが使えない端末では合成せず、L2（Mac）はL1のまま（理由は`kept: unavailable`）。modelが後から使えるようになると、`.kept(.unavailable)`の発話はL3の二段目で合成し直す

### 用語集

- LLMの合成の入力にだけ効く（`contextualStrings`はja-JPで効かない）。S・Dの認識そのものは変えない
- 内容: 設定の`glossary.json`の`terms`（Macは設定Windowの「用語集（1行に1語）」、iPhoneは「用語集を編集」。どちらも1行1語、`~/Library/Application Support/Notetake/glossary.json`相当）+ ownerの名前 + その端末の過去の収録の`<prefix>.speakers.json`の話者名（新しい100収録まで）
- 収録の始め・L3の二段目の始めに引き直す（再起動は要らない）。読めない`glossary.json`は空として続け、上書きしない
- 合成は、用語集の語を、候補のどちらかにある音から選ぶことしかできない。候補のどちらにも無い語は作らない（`proper-nouns`のCER 0.53は用語集を渡しても変わらなかった）

### 検証ゲート（`make verify`）

最終行が`verify: OK`。中身は次の順（どれかが落ちたら止まる）。

1. `swift build`（警告ゼロ）
2. `swift test`（Mac。実Speech・Foundation Modelsのtestを含む）
3. `make app`（mac appのビルド。警告ゼロ・xcodebuildのscheme errorなし）
4. iOS generic buildのコンパイル（署名なし、Watch app同梱、警告ゼロ）
5. iOSシミュレーター（`iPhone 17e`）で`NotetakeEngineTests`（`.build/DerivedDataSim`）。Speechに依存するtestはskipされる
6. iPhone appのシミュレーターbuild（警告ゼロ）

実機・Watchの動作はこのゲートでは分からない。下の「実機で未確認」を参照。

### 計測の要約（改修前 → 改修後）

詳細は`docs/eval/2026-12-11-after.md`（改修前の値は`2026-12-11-baseline.md`、話者分離は`2026-12-11-diarization.md`）と、その後の品質の残り3件の`docs/eval/2026-12-14-quality-gaps.md`（先頭の「まとめ」に改修前後の表）。Macの値は`notetaked eval`（実Speech・実LLM）、iOSシミュレーターはSpeechが使えないので話者分離と固定の候補での合成だけ。**SpeechのCERはMacの値だけで、iPhone実機は未確認**。

- **L0までの時間**: 11.5〜11.6秒 → 0.5〜1.7秒（最も遅いのは小さい声のquiet-voiceの約1.7秒）。L1の確定の遅れも、longで10.7秒 → 1.1秒、短文で3.0〜6.7秒 → 1.9〜3.0秒。デジタル無音（silence）の幻の暫定文は、8.7秒に1回出ていたのを、-70 dBFS以下で止めて0回にした（他のfixtureのL0は±10ms）
- **CER**（`long`・`tech-terms`は2026-12-15の`--repeat 5`、用語集なし → あり。他のfixtureは用語集ありの1回）: L2 ≤ L1、L3 ≤ L2を全fixtureで満たした。longは用語集なしL3 0.0253 < L2 0.0338、用語集ありL3 0.0240 < L2 0.0260。tech-termsはL3 0.1800 / 0.1667 < L2 0.2333。用語集の置き換えの経路の削りすぎを直した後の値（`docs/eval/2026-12-14-quality-gaps.md`の追記）。固有名詞（proper-nouns）のCER 0.53は変わらない（候補のどちらにも音が無い語は作らない）
- **話者分離**（合成fixture8本）: 人数が合う本数は7/8（`conv-3-holdout`の3人が2人のまま）、調整用4本の平均DERは0.107。2026-12-14に過統合の候補を測ったが、既定は変えなかった（`threshold=0.8,constrained=0,merge=0.62`が全8本で合うが幅0.01の1点で、検証用を見て選ぶことになるため）。Macは実時間の約130〜190倍、iOSシミュレーターは約19〜27倍。人の声では未確認
- **合成**（iOSシミュレーター、固定の候補）: Foundation Modelsで動く。用語集の語をDの候補から選べ（CER 0.556 → 0）、候補に無い用語集の語は足さない

### 配置と署名
- **Mac**: ビルドして使うMacはApple M4 ProとMacBook Air M3。どちらも`make install-app`で`/Applications/Notetake.app`を置き、appとdaemonを自己署名identity`Notetake Local Signing`で署名する（`Authority=Notetake Local Signing`）。identityは各Macのlogin keychainに別々に作るので、証明書はMacごとに違う。MacBook Air M3の版は`main`の現行コードで、この署名でマイクとsystem音声の両方が文字起こしされる。M4 Proの版はそのMacで確かめる
  - 自己署名にした理由: appを署名していたApple Development証明書がOCSPで失効し、`backgroundtaskmanagementd`が`Trust evaluate failure`でログイン時自動起動の登録を拒否した（「Operation not permitted」）。Apple Development証明書の失効は`security find-identity -v`に反映されず有効と表示されるので当てにしない
  - 作り方: login keychainに自己署名のコード署名証明書（10年）を作り、codeSignに限って信頼する（信頼しないと`codesign`が`errSecInternalComponent`）。Macごとに最初に1回`scripts/create-local-signing-identity.sh`を実行する（パスワードのダイアログが出る。初回の収録でTCCの許可が出る）。identityが無いMacでは`make daemon`がswift buildの前に失敗する（ad-hocへ落とさないのは、ビルドごとにcdhashが変わりTCCの許可が毎回外れるため）。mac targetは`Apps/project.yml`でManual署名、daemonは`Makefile`の`MAC_SIGN_IDENTITY`

### iPhone / Watch
- **実機に入っているのは改修前の版**（iPhone 16eは`7b5597f`相当、Apple Watch Series 8は`d9bf139`相当）。単独動作・多層・Watchの収録のiPhone保存は実機で動かしていない。再署名にXcodeへのアカウントログインが要る（userは当面しない決定）
- 詳細と入れ替えの注意は`docs/ios-watch.md`

### Macで動いているもの（現行機能の要点）
- 取り込みは`capture-daemon`（生音声をOS tmpへ書く）と`serve`（ライブの層L0〜L2・確定L3・出力・制御）の2process。収録中はL0→L1→L2が流れ（発話に話者は付けない）、収録の停止・区切りの後に、生音声全体を一括で文字起こし・話者分離して`final.md`と`speakers.json`を作る（L3）。Macの合成は1本で、serveの寿命で1つの`FusionService`（中の`FusionGate`）が直列にし、ライブを優先、L3の二段目は行ごとにライブが空の時だけ進む。区切りの後も同じ待ち行列なので、合成の文脈（直前の確定発話）は続く
- `serve`が落ちたら、appが間隔を伸ばしながら（1→2→4→…最大30秒）諦めず再起動し、メニューとライブパネルに「serveを起動 / 再起動」がある。serveの起動・終了・stderrと、serveが送るerror・log（確定の失敗の文を含む）は`~/Library/Logs/Notetake/serve.log`（1MBで`serve.log.1`へ退避）。固まったserve（`SIGSTOP`）も「serveを再起動」で強制終了して起動し直す
- 常時インジケーター: ライブパネルとiPhoneアプリに音量グラフと状態を常に出す（ゼロ音声3秒・開始の猶予5秒・文字が出ない30秒・daemon無応答15秒は初期値）
- エラー表示: アイコン（`exclamationmark.triangle` / `waveform`）+ メニュー1行 + ライブパネルの赤い帯。**エラーの状態が回復したら消える**（`ErrorBook`、keyごと）。操作を断ったエラーは10秒の一時表示、収録を止めると収録の処理のエラーは消える。`再開待ち`が10秒続くと`capture.<source>.retrying`のエラーになる。spec: `docs/superpowers/specs/2026-11-19-error-indicator-design.md`（末尾の実装で決めたことが正）
- 入力機器: 常に`--input-device`を渡し、保存値が無ければ`BuiltInMicrophoneDevice`。Continuity Capture（`ccwd` / `ccwl`）の機器は選択肢と自動追随から除く。OSの既定への追随はしない（AirPodsはパネルで選んだ時だけ）。pin先が切れたら録音を止めずOS既定へ落ち、表示も「既定」に戻る（前回のpinは覚えない）。内蔵マイクが既定の経路で、収録中にOSの既定をiPhoneのマイクへ替えても、segの`input.name`は内蔵のまま音声が続く
- マイクの取り込みは入力だけのAUHALで行う。`AVAudioEngine`は出力機器と組になるため、既定の入力が出力（AirPods）と違うと`start`が`-10868`で失敗するか、成功しても音声が届かなかった。作り直す契機: 既定の入力・機器の一覧・サンプルレートの変化、開始失敗、音声が5秒届かない時（`CaptureStall`）
- system音声はScreenCaptureKitで取る（macOS 27ではCoreAudio Process Tapだと音質が劣化した）。音を出すprocessが無い間も無音のbufferが届き続ける。Screen Recording TCC許可が要る
- 蓋を閉じると内蔵micは`-120.0 dBFS`のゼロ音声になり（機器は残る）、開けると約10秒で戻る。system音声（ScreenCaptureKit）は蓋を閉じても取れる

## 環境と注意

- **userの収録中は、`make install-app`・iPhone / Watchへのinstall・入力音量の変更・appとdaemonの停止をしない**（収録の持続が最優先）。入れ替えはuserの了承を得てから
- **iPhone / Watchのinstall・更新は`docs/ios-watch.md`に従う**（順序と受け取り箱の注意がある）
- **署名の切り替えが入るとTCC（マイク / システム音声 / Screen Recording）の再許可が出る**。userが画面の前にいる時に行う。`tccutil reset Microphone|AudioCapture|ScreenCapture io.github.bash0c7.notetake`でリセットできる。appが子processで起動したdaemonの許可は親app（Notetake.app）に帰属する
- **`make daemon`の署名が終わる前にbinaryを起動しない**: amfidが署名を無効と判定し、Gatekeeperがbinaryをゴミ箱へ移す。ビルド完了後に起動する
- **ビルドは必ずMakefile経由**。`Makefile`は`PATH`を`/usr/bin`系とhomebrewに固定している（`~/.swiftly/bin`先頭だとXcode 27のSDKと合わないSwiftで`swift build`が落ちるため）
- **`make verify`と実機向けのxcodebuildを並行させない**。収録中だと特に、メモリ不足でbackground taskが落ちる（issue #9）。`device` skillは`.build/DerivedData-device`を使い、`make verify`のDerivedDataと分けている。コンパイルの真偽は`make verify`だけが決める（reviewerが通ると見たものが落ちた例が3回: `#Preview`の型検査の内部エラー、`@MainActor`クラスのstaticの非隔離参照、`@Sendable`クロージャが捕まえる生ポインタ）
- **zshでは`log`が組み込みと衝突する**ので`/usr/bin/log`を使う
- **前面の`sleep`はClaude Codeで使えない**。待ちを含む確認はscriptを`run_in_background`で走らせ、終了の知らせを待つ
- **`.superpowers/`は`.gitignore`、`docs/superpowers/`は`~/.config/git/ignore`で無視される**。追跡されているのは古いspec・plan（`2026-10-03-batch-finalize-redesign-design.md`・`2026-10-06-finalize.md`まで）だけで、それ以降のspec・planは未追跡でそこにしか無いので消さない。worktreeには無いので、planは元のcheckoutの絶対pathで読む
- **`swift package resolve`はkeychain照会で落ちる**ので`swift package --disable-keychain --disable-netrc resolve`。binaryTarget（FluidAudio）の取得にネットが要る。ja-JP音声モデルは取得済み
- **Bash sandboxでは**git push・`gh`の資格情報が読めない（sandboxを無効にして実行。`~/.gitconfig`が読めない時は`GIT_CONFIG_GLOBAL=/dev/null`）。`make verify`はDerivedDataにpackageが無い初回だけsandbox内で止まりうる（sandbox外で実行）
- **音を出す実機テストは避ける**（イヤホンへ流れ続けるため）。確定の検証は`.claude/skills/daemon-realtest/scripts/silent-finalize.py`で生音声を作ってserveで確定させる。`say`をスピーカーから出してもmicは約-60 dBFSで認識されない
- **蓋を閉じている間は内蔵micがゼロ音声になる**ので、赤の「音声がゼロです」にはならず蓋の情報表示になる（判定は単体テスト済み）
- **mac appの起動は`open /Applications/Notetake.app`**（binary直起動はUIが壊れる）。収録の操作と状態の確認は`notetaked ctl <start|stop|rotate|panel|status>`（`.claude/skills/mac-app/scripts/ntctl.sh`。appのUnix domain socket（`state/control.sock`、0600、peerのuidを確認）へ送りフォーカスを取らない。Distributed Notificationは放送で観測されるため使わない。2026-12-14にMacの実機で`start` / `stop` / `rotate` / `panel` / `status`を確認済み）。メニューの自動操作は`.claude/skills/mac-app`（メニュー項目の文字列に依存。メニューの文言を変えるときはskillも直す）。メニューは「収録開始」「収録停止」、ライブパネルは「セッション開始」「セッション終了」で食い違ったまま（`MenuContent.swift` / `LivePanelView.swift`）
- 開発機はApple M4 ProとMacBook Air M3。Foundation Models（`polish`）はApple Intelligence有効なMacで動き、sessionあたり4096 token（`--max-characters`でchunkを小さくできる）
- 状態ファイル（`~/Library/Application Support/Notetake/state/`）で今使うのは`process.heartbeat`・`capture-desired.json`・`capture-actual.json`・`capture-daemon.lock`。`capture-command.json`・`capture-event.json`・`capture.heartbeat`・`current-session.json`と`.tmp-`を含む一時ファイルは、どのprocessも読まないので手で消してよい
- 内蔵マイク+スピーカーで`--source both`収録すると、スピーカーの音をマイクが拾い、system音声とほぼ同じ内容がmic側にも別発話として二重に載る。同一Mac上のmic / system segは統合しない設計（`Reconciler`の同一deviceは統合しないガード）で、アプリ内`polish`も要約しない設計のため解消しない。**アプリ側で重複排除しない**（userの判断）。回避: ヘッドホン（AirPods等）をマイクにする、または`final.md`を外部の汎用AIへ渡して整形してもらう

## user決定（今も有効）

- **Xcodeへのアカウントログインはしない**。iPhone / Watchは最近使っていないので後回しにし、mac appを安定して使えることを優先する。iPhone / Watchに関わるほかの決定は`docs/ios-watch.md`
- 話者分離は、合成fixtureで評価した（`docs/eval/2026-12-11-diarization.md`）。人の声での効果は、userの日頃の利用で確かめる。人数が合わなければ人数を指定して確定し直す（Mac: 「収録の話者」window、iPhone: 収録の詳細、CLI: `--speakers N`）
- **issue #23（Macが収録していない時間のWatch / iPhoneのsegを収録として取り込むか）は不要になった**。Macはもうpeerのsegを受け取らず、Watchの収録はiPhoneが自分の収録として保存するため。issueはcloseしていない（userが決める）
- ライブパネルの入力デバイス選択は、設定Windowでなくライブパネルだけに置く
- watchOSシミュレーターのruntimeは入れない（ディスクが足りない）。iOSシミュレーターのbuildも、既存の`.build/DerivedData`・`.build/DerivedDataSim`だけを使う

## 未確認・既知の問題

### 実機で確かめたこと（2026-12-14、Mac）

Mac appを`make install-app`で入れ直し、実機のMacで確かめた。**確かめたのは`49690a0`のbuild（品質改修の前）**。品質改修（L3のライブへの倒し先、Dの句ごとの切り分け、L0の抑制、`Segment.runs`）は実機で未確認（下の「実機で未確認」）。そのため、下の「serveでのL3の二段目」は、当時の二段目の確認で、その後に足して12-16に外したライブへの倒し先は含まない。

2026-12-15に、`main`（`679f2a2`、品質改修を含む）をこのMac（M4 Pro）へ`make install-app`で入れ替えた。確かめたのは、ビルドの警告ゼロ・署名・app / capture-daemon / serveの起動と`serve ready`・`notetaked ctl status`が応答する（停止中）ことまで。同日、実マイク（MacBook Proのマイク + system音声、約1分、2人）で収録した。L1の全行に`runs`が付き、L1は発話の終わりから約0.4〜1.1秒で出た。停止後の確定で、二段目の合成が不採用の1発話に`kept_detail: "live"`が付き、ライブの文へ倒れた。この時、ライブのL2が後半の句を落としていたので、`final.md`でも消えた（用語集の置き換えの経路の削りすぎ。直したが、直したbuildの実収録は未確認）。

- `rotate`の2連打（収録の記録が混ざらない）
- 停止の即時性（`stop`の直後にcapture-daemonが止まる）
- serveを`kill -9`した後の収録の再開（resume）
- capture-daemonを`kill -9`した後の回復
- serveでのL3の二段目
- 新しい収録の最初の発話が、ライブパネルに表示されること
- `notetaked ctl`の`start` / `stop` / `rotate` / `panel` / `status`

### 実機で未確認

**iPhone・Watchの分は、どれも実機で動かしていない。Macは上の「実機で確かめたこと」以外が未確認**（確かめたのは、コンパイルと、Macの`swift test`・`notetaked eval`・iOSシミュレーターのtestだけのものを含む）。

- **今回の品質改修（2026-12-14）の分**:
  - Speechが返す`runs`（run単位の時刻）が、実Speechの実収録で壁時計へ正しく直ること（`LivePieceLocator`）。`timed.jsonl`の大きさが見積もり（約0.5〜0.8MB/時間）に収まること
  - L0の抑制（-70 dBFS以下）が、静かな部屋（-60〜-70 dBFS）の実機で、幻の暫定文を止めつつ小さな声を止めないこと。閾値は実収録3456件の`level_dbfs`（無音以外は最低-64.9）とfixtureから決めた

- **Mac**:
  - 実マイク・system音声での、ライブの3層（L0→L1→L2）の通し。`notetaked eval`は音声ファイルを実時間で流す測定で、収録の通しではない
  - 設定Windowの用語集の操作（1行1語の入力・保存・保存後の`serve`への反映、読めない`glossary.json`のとき上書きしないこと）
  - 用語集の保存後、次の収録からL3の二段目へ反映されること（設定Windowでの確認はuserが後回しにした）
  - **ライブを共通の部品（`LiveRecordingSession`・`SourceLane`の`tail`）へ移した**分。実機（実収録・実daemon）では動かしていない。確かめること:
    - 2 source（mic + system）の同時収録で、発話がsourceごとに正しい名前・機器で`timed.jsonl`に入ること
    - resume（serveの強制終了後の再開）の`timed.jsonl`の細部: `seq`が続き、`session` / `device`が二重にならないこと。収録の記録を作る前に落ちた場合も、取り込みが止まらず新しく始まること（再開そのものは確認済み）
    - `rotate`の連打で、旧収録の最後の発話が旧prefixで届くこと（連打そのものは確認済み）
    - 停止の後の、最後の数秒の発話が出ること。`daemon-realtest`の、消灯中のsystem音声の取り込みが変わらないこと
  - 区切りの後、新しい収録のライブ表示の始まりが、旧収録の`finish`（最大約5秒）を待つ。音声は先頭から読むので欠けない。遅れの大きさは実機で見る
  - 閉じる時の待ちは、停止の始めから合計5秒。laneの出し切り（最後の発話の確定）は切らず、残りの時間で合成を待つ。出し切りが長いと最後の発話がL1のまま閉じやすくなる（L3の二段目が合成し直す）。出し切りにかかる時間は実機で見る（laneの出し切りはiPhoneにもあるが、合成の待ちはMacだけ）
  - `ServeSession`の順序（停止・区切り・再開・終了・開始の失敗・望む停止の再試行・確定し直しの拒否）は、偽の部品を差し込んだ`ServeSessionOrderTests`で固めた。実機（実daemon・実Speech）では動かしていない。順序の部品（`SerialWork`・`ServeLiveBridge`・`ServeResume`）にも別にテストがある
  - 同じ秒の中での開始→区切り→区切りで、3つ目のprefixが1つ目と重なる不具合を、この順序のテストが見つけて直した（直前のprefixより前へ戻さない。この割り当ては`RecordingPrefixAllocator`へ出して単体のテストもある）。実機の収録では確かめていない
  - Mac appで、L0（暫定）の更新が発話一覧を代入し直さなくなった（`LiveDisplayModel`）。SwiftUIの描き直しが実際に減ったかは実機で未確認
  - serveの監督の判断（再起動・失敗の数え方・孤児の選別・スリープ復帰の猶予）は、Coreの単体テストで固めた。実機では未確認。「意図した停止」の判定（`DaemonClient`の同一性）はapp側に残り、テストが無い
- **iPhone・Watchのライブを速報S 1本にした分（issue #29）: 未検証**。コードは変えたが、実機（iPhone 16e・Apple Watch Series 8）には入れていない。確かめること（入れ方は`docs/ios-watch.md`）:
  - 最初の文字までの中央値が1.5秒以下であること
  - 停止後に`final.md`ができ、ライブより字が多いこと（ライブの欠けをL3が埋めること）
  - 30分以上収録して、止まり・電池・発熱に問題が無いこと
- **iPhone**（`docs/ios-watch.md`に詳細）:
  - 実機のmic収録、Speech（S・D。シミュレーターではSpeechが使えない）、Foundation Models、FluidAudio、FOAの方位
  - 背面受信（Watch受信モード）とmic収録の両立（audio sessionの`.mixWithOthers`）
  - `BGContinuedProcessingTask`: 実機での継続時間と、bundle IDの接頭辞の識別子（`io.github.bash0c7.notetake.ios.finalize` / `....finalize.*`）が通るか。通らなければ前面だけで続く
  - 電池・発熱、区切りで新旧の文字起こしが並行する間のメモリ、「ファイル」appから`Documents`が見えること、画面の見た目
  - app層の型（`MobileFinalizer`・`WatchRelayCoordinator`・`WatchWakeTaskController`・`WatchListeningController`・`MobilePolisher`など）は自動テストが無く、build通過までの確認。切り出した`@Observable`の型を経由する表示（`watchStatus`・`watchStreams`・`listeningMode`）が画面に更新されること
  - 確定の中断からの再開（`MobileFinalizer`。`BGContinuedProcessingTask`の期限切れ・前面に戻った時に、先頭へ戻して続きから行くこと）
  - ライブの音声が`LiveRecordingSession.feed` → `SourceLane`の2段（actorを2回またぐ）で届くので、音声の取りこぼしが無いこと（テストでは差が出ていない）
  - 整形は、合成と同じ`SystemLanguageModel`（`.permissiveContentTransformations`）を使うようになった（改修前は既定のguardrails）。整形の出力と、断られる頻度を実機で見る
- **Watch**: 手首を下げた時の挙動、終わりの印の送信、Watch→iPhone（受け取り箱→取り込み→`final.md`）の通し。watchOSシミュレーターのruntimeは入れていない（userの決定）ので、Watchのコードはコンパイルしただけ
  - Watchの転送の部品を分けた（`WatchRecorder`・`WatchChunkTransferQueue`・`ChunkTransferLedger`）。配線と`WCSession`は自動テストが無い（規則だけ`ChunkTransferLedger`のテストで固めた）。確かめること: 小片の転送、失敗した小片の1回だけの再送、終わりの印の送信、`WCSession`が有効になる前に積み残した小片・印が、有効になった後に送られること
- **話者分離**: 人の声での効果は未確認。合成fixtureで評価した（このMacの日本語の声は全て同じ音だったため、話速・声の高さ・声道の長さの読み替えで話者を作った）。**戻し方**（人の声で、同じ人が複数に分かれる過分割が増えた時）:
  - 場所: `Sources/NotetakeEngine/Diarization/OfflineSpeakerDiarization.swift`の`DiarizerTuning.offlineTuned`（`clusteringThreshold: 0.875`、`clusteringThresholdWithSpeakers: 0.7`、`vbxFa: 0.3`、`minSegmentDuration: 0.5`）
  - 過分割が増えた時: まず`clusteringThreshold`を上げる（0.9。合成では`3-backchannel`のDERが悪化する）。それでも直らなければ`vbxFa`を改修前の0.07へ戻す（過統合が戻る）。全部戻すなら`defaultTuning(for: .offline)`を`.fluidAudioDefault`（`threshold` 0.6、`Fa` 0.07、`minSegmentDuration` 1.0）にする
  - 逆に人が1人にまとまる過統合が出た時は`clusteringThreshold`を下げる（0.85。0.8以下は合成で1人が割れた）
  - 検証は`notetaked eval --diarize-grid Tests/NotetakeEngineTests/Fixtures/eval/{conv,mono}-*.wav`（値は合成fixtureのもの）

旧来のMac側の未確認:

- **ログイン時の自動起動**: 再ログイン後に実際に自動起動するか（登録の判定は`enabled, allowed`）
- **再開待ちが10秒続くと警告にする**判定（Coreで単体テスト済み、実機では未確認）
- エラー表示: `31996c0`以降の版のキー付きの帯・一時表示の見た目、ディスク満杯からの回復（実機で再現していない）
- serve: 孤児のserve（このappのclientが持たないprocess）の`SIGKILL` / serve不在の間にパネルの「セッション開始」を押した時の挙動（文字の一覧が消える）/ **serveが最初に落ちた理由は不明**（stderrの行き先もcrash reportも無かった。次に落ちたらまず`serve.log`の終了理由を見る）/ appの起動3秒後にsignal 9でserveが終わり、すぐ起動し直された記録が1回あり、誰が止めたかは未調査
- マイク: 3時間の収録が止まった事故（`144154`）の引き金は再現できていない。`CaptureStall`の途絶の見張りは単体テストだけで実機では動かしていない。固定した機器の物理切断（`blueutil`）をAUHAL化の後に確かめていない / `ccwl`（無線）の値、AirPodsを選んだ後の切断（`inputReset`で内蔵へ戻る流れ）、パネルのドロップダウンを開いての目視
- micもsystemも`-120.0 dBFS`（完全な無音）のまま録音中の表示が続いた事故は原因未確定（その時の版の署名が`Authority=(unavailable)`だった。署名との関係は未確認）。今は常時インジケーターで気づける
- 長時間のsystem音声: 最小構成（映像を使わない`width/height=2`）のScreenCaptureKitストリームが数時間持つか / 複数ディスプレイでの`SCShareableContent.current.displays.first`の妥当性
- ライブインジケーター: 蓋を閉じている最中のパネルの文言（観測不能）/ 最小化でのマイクの点 / 欠測の赤（daemonの取り込みが止まる状況）
- 確定: 停止から確定までの通しと、「収録の話者」windowでの確定の失敗・再試行の表示の実機確認が薄い

### 既知の制限（userに影響があるもの）

- **合成の作りすぎ検査（`FabricationGuard`）の限界**（受容した限界。検査は「候補に無い内容を足さない」の最優先で、完全ではない）:
  - 読みの置換を許す規則のため、かな1〜3文字の削除塊が用語集の語に化けうる
  - 4文字以上の共通語幹（「いたしま」など）をはさむ1箇所の肯定と否定の反転、共通区間をはさむ複数箇所の混合が通りうる（候補間の切り替えを共通する4文字以上の区間の中だけに限った規則の帰結）
- **候補間の誤った選択は防げない**: S・Dのどちらかが間違った語を出し、合成がその間違いを選ぶことがある。`tech-terms`では、ライブの合成が「アクター」を「アクティ」に書き換えて採用した（L2のCERがL1と同じ0.2333）。候補のどちらにも無い語は直せない
- **削りすぎ検査は、用語と字を一部共有する言い間違いの置換で、短文を誤って不採用にしうる**（不採用はL1に倒れるだけ）
- **Macの整形（`notetaked polish`）はserveの`FusionService`（`FusionGate`）の外**。別processで起動するので、収録中に押すとライブの合成とmodelを同時に呼ぶ（iPhoneは同じ`FusionService`を通し、合成と同じ`SystemLanguageModel`（`.permissiveContentTransformations`）で整形する。Macの`polish`は既定のmodel）
- **生音声は7日で消える**（iPhone。確定が済んだものを起動時に消す）。確定し直し（人数を指定した話者分離のやり直し）ができるのは、生音声がある間だけ。Macの生音声は`$TMPDIR/notetake-capture/`でOS任せ
- **合成は端末ごとに1本の待ち行列で、未処理の上限は3**。超えると古い発話の合成を諦めてL1のままにする。停止・区切りでは、閉じる操作の開始（laneの出し切りを含む）から最大5秒で合成の残りを待ち切り、間に合わなかった分はL1のまま閉じる（L3の二段目が合成し直す）
- 合成後のL3の文で、句の境界の語（「ます」など）が隣の句の語尾と2〜3文字重なることがある（Dのrunを句ごとに切る時、境界をまたぐ語が切れ端の先頭に入る）
- 無音・雑音への幻聴（「あ」など）は**L1に残る**（デジタル無音で確認。止めたのはL0の暫定文だけ）。合成は1文字以下の候補を呼ばず（`kept(skipped)`）、幻聴を語に育てない
- 話者分離: 合成fixtureでも、3人の会話が2人にまとまる（検証用`conv-3-holdout`。**既定は変えていない**）、長い発話の途中の約4秒が「発話なし」と見なされる取りこぼしが残る。調整の幅は狭い（`docs/eval/2026-12-11-diarization.md`）。2026-12-14の測定（`docs/eval/2026-12-14-quality-gaps.md`）で、併合の閾値0.62（`threshold=0.8,constrained=0,merge=0.62`）は全8本で人数が合うが、幅0.01の1点（0.61は検証用、0.63は調整用が外れる）なので採らなかった。別の声の型・人の声の検証用が要る
- iPhone: 確定の再試行タイマーが無い（次の起動か前面化の回復、または手動の確定し直しで続きから行く）。生音声を書けないbufferは文字起こしにも流さないので、ディスクが満杯だとライブも止まる（画面にエラーを出す）。Watchの収録の細かい制限は`docs/ios-watch.md`
- Macの収録中、改訂の再送が書き込み中断と重なると、L1の表示のままの発話が1件出うる（記録は正しい）

### 既知の挙動・見送り（Mac）
- エラー表示（`error-indicator`）:
  - 確定を諦めた収録が生音声ごと残っている間は、確定し直すまでアイコンが警告のまま（起動時の回復が`final.<prefix>`を報告し直す）
  - serveが動いていない間（初回起動・出力先未設定を含む）もアイコンは警告（`hasError`が`serveIndicator`を数える）
  - 置き換えたserveのeventはエラー以外も捨てる（`AppModel`が`eventClient === client`でないeventを捨てる）
  - 手動の確定し直しの失敗は、確定済みの収録なら`gaveUp`として数えられないため、serveの再起動で消える
  - 1秒以内に別の通知が2件出ると先の1件を失う（`notice`はsourceごとに1件で、実状態は1秒ごとにしか書かない）
  - テストで固定していない: `AppModel`・`AppErrorModel`の呼び出し箇所（どの操作として報告するか、回復・停止での解消・通知の送出）、`ServeSession`のエラーのkeyの選びと回復・解消の送り（順序は`ServeSessionOrderTests`で固めたが、`error`の`key`と`resolved`は比べていない。`ServeErrorReporter`は単体のテストのみ）、整形とログイン項目の回復、`ServeSupervisor`の「意図した停止」の判定。目視のreviewのみ（監督の判断はテスト済み）
- ライブインジケーターのdeferredのminor（使っていて困ったら直す）:
  - 停止中のモニター（`MicLevelMonitor`）は「使える入力なし」になると、同じ固定先では`start`が何もしない。蓋を開けても開き直さず、起動に失敗しても同じ機器では再試行しない
  - `startRecording`の`isStartPending`の安全網は10秒。収録の開始が10秒を超えると解除され、モニターとdaemonがマイクを取り合いうる
  - `RecordingLevelReader`（`PCMTailReader`）はファイルを開いたまま同じoffsetで読み進めるので、縮んだ・作り直されたファイルに追従しない
  - `StatusArea`の判定文言は`lineLimit(1)`でパネルの最小幅480ptでは切れうる。`polishNote`（`LivePanelView` / `MenuContent`）には`lineLimit`が無い
  - `AppModel`の蓋閉じ判定（内蔵mic）は近似で、単体では固定されていない（`IndicatorJudge`の判定部分は単体テスト済み）
- 区切り（`rotate`）は中間の停止statusを出さないため、録音中に変えた設定（名前・保存先）の`restartPending`再起動は、次の明示的な停止まで持ち越す（`restartPending`を適用するのは`!isRecording`のstatusだけ）
- `DaemonClient`: stdout chunkごとに`Task { @MainActor }`で`consumeStdout`を呼ぶため、順序がFIFO前提（AsyncStreamで直列化していない）

## 次にやること

1. **Macのライブの確定S（2026-12-17）を実収録で確かめる**: 実装・`make verify`・最終reviewまで済み、実機では未確認。`make install-app`の後の普段の会議で、L1の欠け（L3と比べる。`scripts/measure/union.rb`は`notetaked bench`のtsvを読むので、`timed.jsonl`のL1・L3をtsvへ変える小さなscriptが要る。まだ無い）、降格のlog（`serve.log`の「確定S」）、停止・区切りの最後の発話が残ることを見る。根拠の計測は実収録の抜粋10本で、欠け率が速報S 4.8%・確定S 1.7%（`scripts/measure/README.md`）

2. **iPhone / Watch**（issue #29。ライブは速報Sの高速表示に特化。branch `mobile-fast-live`のdraft PR #30の本文に、今の状態・実機で分かったこと・次のplanをまとめた。**続きはそのPRを読んでから**）: iPhoneのライブは速報S 1本にした（`make verify`済み）。有線の実機はiPhone 13 Pro（device skillは16eに固定されていて取り違えた。端末idは`devicectl list devices`で確かめる）。13 Proの短い収録では最初の文字まで中央値0.89秒（量が少なく未判定）。L3がWatch収録の`watch.pcm`を見ない不具合を見つけた（未修正）。次はWatchの速報表示（設計はuser承認済み、planは承認待ち）
3. **userが画面の前にいる時**: 設定Windowの用語集（入力・保存・次の収録への反映。userが後回しにした）と、実マイク・system音声のライブの3層、静かな部屋でのL0の抑制を確かめる。Macの版を入れ替える時は、userの収録中でない時に了承を得て`make install-app`
4. **userの日頃の利用から**: 話者分離の過分割・過統合、合成の誤選択、再ログイン後の自動起動の問い合わせを受ける。Watchの電池・中断・連続録音は`docs/ios-watch.md`
5. **Web版の構想**（issueは未作成、設計もspecも無い）: Googleログイン必須、データはGoogle Driveを正（ローカルはバッファ）、認可はGoogle OAuthでkeychain等の秘匿保存は使わずログインの都度取得、フロントはPicoRuby:wasmで完結、許可するアカウント（任意のGoogleか特定のWorkspaceドメインか）はサーバー起動時の設定で固定。まず、トークンをメモリ上のみで扱うOAuth（Authorization Code + PKCE等）、PicoRuby wasmからのHTTPS / fetch、Drive REST APIのscopeを調査する
6. 次に落ちたserveがあれば、`~/Library/Logs/Notetake/serve.log`から終了理由を見る

## 参照

- 今回の改修: spec `docs/superpowers/specs/2026-12-11-standalone-multilayer-design.md`、plan `docs/superpowers/plans/2026-12-11-standalone-multilayer.md`（どちらもgit未追跡）。計測は`docs/eval/`（`2026-12-11-baseline.md`・`spike.md`・`diarization.md`・`after-mac.md`・`after.md`）
- 設計spec（最初の全体設計。収録中の話者分離を前提にしていて古い部分がある）: `docs/superpowers/specs/2026-09-12-notetake-design.md`。確定の設計: `2026-10-03-batch-finalize-redesign-design.md`。他は同dirの`specs/`・`plans/`（新しいものはgit未追跡）
- エラー表示: `docs/superpowers/specs/2026-11-19-error-indicator-design.md`、plan `docs/superpowers/plans/2026-11-19-error-indicator.md`（plan Task 5の記述は古く、specの追記が正。ともにgit未追跡）
- iPhone / Watch: `docs/ios-watch.md`（Watch継続収録のspecもそこから辿る）
- 課題: GitHub issues（openは#23のみ。#23は不要になった）。public repo: https://github.com/bash0C7/notetaked（default `main`）
- 検証コマンド: `make verify`（ゲート。最終行`verify: OK`）/ `make test` / `make daemon` / `make project` / `make app` / `make install-app` / `make register-login-item`。計測: `.build/release/notetaked eval <wav...>`
