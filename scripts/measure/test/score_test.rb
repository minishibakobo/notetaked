# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require_relative "../score"

class ScoreTest < Minitest::Test
  SCORE_RB = File.expand_path("../score.rb", __dir__)
  # 全部ちがう字。部分列を作れば編集距離と欠けの位置が一意に決まる。
  DISTINCT = "あいうえおかきくけこさしすせそたちつてとなにぬねのはひふへほ"

  def eval_txt(ref, hyp)
    Measure::Score.evaluate(ref, hyp, hyp_format: :txt)
  end

  def tsv(*rows)
    rows.map { |r| r.join("\t") }.join("\n") + "\n"
  end

  def eval_tsv(ref, *rows)
    Measure::Score.evaluate(ref, tsv(*rows), hyp_format: :tsv)
  end

  # ---- 正規化 ----

  def test_正規化は空白_句読点_記号を除く
    assert_equal "今日は晴れです", Measure::Score.normalize("今日は、 晴れ　です。")
    assert_equal "ab", Measure::Score.normalize("a-b!?")
    assert_equal "ab", Measure::Score.normalize("a＋b")
  end

  def test_正規化はNFKCで全角半角をそろえる
    assert_equal "ABC123ア", Measure::Score.normalize("ＡＢＣ１２３ｱ")
    assert_equal "ABC123ア", Measure::Score.normalize("ＡＢＣ１２３ア")
  end

  def test_聞き取れない印と長音は残る
    assert_equal "あ〓い", Measure::Score.normalize("あ〓い")
    assert_equal "コーヒー", Measure::Score.normalize("コーヒー")
  end

  # ---- 編集距離 ----

  def test_完全一致はCER0
    r = eval_txt("今日は晴れです\n明日は雨でしょう\n", "今日は晴れです\n明日は雨でしょう\n")
    assert_equal 15, r[:ref_chars]
    assert_equal 15, r[:hyp_chars]
    assert_equal [0, 0, 0], [r[:deletions], r[:insertions], r[:substitutions]]
    assert_in_delta 0.0, r[:cer]
    assert_equal 0, r[:long_gap_blocks]
    assert_equal 0, r[:long_gap_chars]
  end

  def test_1字欠け
    r = eval_txt("今日は晴れです", "今日は晴です")
    assert_equal [1, 0, 0], [r[:deletions], r[:insertions], r[:substitutions]]
    assert_equal 7, r[:ref_chars]
    assert_equal 6, r[:hyp_chars]
    assert_in_delta 1 / 7.0, r[:cer]
  end

  def test_1字余分
    r = eval_txt("今日は晴れです", "今日はは晴れです")
    assert_equal [0, 1, 0], [r[:deletions], r[:insertions], r[:substitutions]]
    assert_in_delta 1 / 7.0, r[:cer]
  end

  def test_1字置換
    r = eval_txt("今日は晴れです", "今日は晴れだす")
    assert_equal [0, 0, 1], [r[:deletions], r[:insertions], r[:substitutions]]
    assert_in_delta 1 / 7.0, r[:cer]
  end

  def test_句読点と空白だけの差はCER0
    r = eval_txt("今日は、晴れです。", "今日は 晴れです")
    assert_in_delta 0.0, r[:cer]
  end

  def test_全角半角の差はCER0
    assert_in_delta 0.0, eval_txt("ＡＢＣ１２３", "ABC123")[:cer]
  end

  def test_聞き取れない印は1字として数える
    r = eval_txt("あ〓い", "あい")
    assert_equal 3, r[:ref_chars]
    assert_equal [1, 0, 0], [r[:deletions], r[:insertions], r[:substitutions]]
    r2 = eval_txt("あ〓い", "あ〓い")
    assert_in_delta 0.0, r2[:cer]
  end

  def test_長音は文字として数える
    r = eval_txt("コーヒー", "コヒ")
    assert_equal 4, r[:ref_chars]
    assert_equal 2, r[:deletions]
  end

  def test_漢数字と算用数字は同じに直さない
    r = eval_txt("三人", "3人")
    assert_equal 1, r[:substitutions]
  end

  def test_複数行は連結して数える_ラベルとコメントと空行は除く
    ref = "# 抜粋1\n\n[A] 今日は\n[B] 晴れです\n   \n# end\n"
    r = eval_txt(ref, "今日は晴れです")
    assert_equal 7, r[:ref_chars]
    assert_in_delta 0.0, r[:cer]
  end

  def test_refが空ならCERは出さない
    r = eval_txt("# だけ\n", "あ")
    assert_equal 0, r[:ref_chars]
    assert_nil r[:cer]
  end

  # ---- 連続した欠けの塊 ----

  def test_10字以上の欠けの塊を数える
    hyp = DISTINCT[0, 5] + DISTINCT[15..]
    r = eval_txt(DISTINCT, hyp)
    assert_equal 10, r[:deletions]
    assert_equal 1, r[:long_gap_blocks]
    assert_equal 10, r[:long_gap_chars]
  end

  def test_9字の欠けは塊に数えない
    hyp = DISTINCT[0, 5] + DISTINCT[14..]
    r = eval_txt(DISTINCT, hyp)
    assert_equal 9, r[:deletions]
    assert_equal 0, r[:long_gap_blocks]
    assert_equal 0, r[:long_gap_chars]
  end

  def test_離れた2つの塊は別々に数える
    hyp = DISTINCT[0, 3] + DISTINCT[13, 5] + DISTINCT[28..]
    r = eval_txt(DISTINCT, hyp)
    assert_equal 20, r[:deletions]
    assert_equal 2, r[:long_gap_blocks]
    assert_equal 20, r[:long_gap_chars]
  end

  def test_9字と9字の離れた欠けは塊にならない
    hyp = DISTINCT[0, 3] + DISTINCT[12, 6] + DISTINCT[27..]
    r = eval_txt(DISTINCT, hyp)
    assert_equal 18, r[:deletions]
    assert_equal 0, r[:long_gap_blocks]
  end

  # 欠けの内側に、仮説の隣接字と同じ字がある入力。同コストの経路が複数あり、
  # 一致を先に選ぶと欠けが割れて塊の数が減る。
  def test_欠けの内側に隣接字と同じ字があっても12字は1塊
    ref = "今日は会議です" + "がそれでよいと思いますの" + "お願いします"
    hyp = "今日は会議です" + "お願いします"
    r = eval_txt(ref, hyp)
    assert_equal 12, r[:deletions]
    assert_equal 1, r[:long_gap_blocks]
    assert_equal 12, r[:long_gap_chars]
  end

  def test_繰り返しを含む20字の欠けは1塊
    r = eval_txt("それでそれでそれで本当にそうだと思うんですよね", "それで")
    assert_equal 20, r[:deletions]
    assert_equal 1, r[:long_gap_blocks]
    assert_equal 20, r[:long_gap_chars]
  end

  def test_先頭と末尾の欠けも塊
    r = eval_txt(DISTINCT, DISTINCT[10, 10])
    assert_equal 20, r[:deletions]
    assert_equal 2, r[:long_gap_blocks]
    assert_equal 20, r[:long_gap_chars]
  end

  # ---- tsv ----

  def test_tsvはfinalだけを時刻順につなぐ
    r = eval_tsv("あいう",
                 ["final", 4000, 2000, 3000, "", "いう"],
                 ["volatile", 500, 0, 500, "", "ざ"],
                 ["final", 1500, 0, 1000, "", "あ"])
    assert_equal 3, r[:hyp_chars]
    assert_in_delta 0.0, r[:cer]
  end

  def test_tsvの先頭に見出し行があっても読める
    r = eval_tsv("あ", %w[kind received_ms start_ms end_ms speaker text], ["final", 1, 0, 1, "", "あ"])
    assert_in_delta 0.0, r[:cer]
  end

  def test_tsvのfinalの遅れは到着から終端を引いた中央値_p90_最大
    r = eval_tsv("あ",
                 ["final", 1500, 0, 1000, "", "あ"],
                 ["final", 3200, 1000, 3000, "", "あ"],
                 ["final", 5900, 3000, 5000, "", "あ"],
                 ["final", 8100, 5000, 8000, "", "あ"],
                 ["final", 10_300, 8000, 10_000, "", "あ"])
    d = r[:final_delay_ms]
    assert_in_delta 300, d[:median]
    assert_equal 900, d[:p90]
    assert_equal 900, d[:max]
  end

  def test_偶数個の中央値は中2つの平均
    r = eval_tsv("あ",
                 ["final", 1100, 0, 1000, "", "あ"],
                 ["final", 3500, 2000, 3000, "", "あ"])
    assert_in_delta 300, r[:final_delay_ms][:median]
  end

  def test_暫定の初回表示の遅れ_finalの範囲に重なる最初のvolatile
    r = eval_tsv("あ",
                 ["volatile", 700, 0, 800, "", "x"],
                 ["volatile", 400, 0, 500, "", "x"],
                 ["final", 1500, 0, 1000, "", "あ"],
                 ["volatile", 2700, 2200, 2500, "", "x"],
                 ["final", 3200, 2000, 3000, "", "あ"],
                 ["volatile", 9000, 9000, 9500, "", "x"])
    v = r[:first_volatile_delay_ms]
    assert_in_delta 550, v[:median]
    assert_equal 700, v[:max]
    assert_equal 2, v[:count]
  end

  def test_finalの始まりより前の音だけの暫定は遅れに数えない
    r = eval_tsv("あ",
                 ["volatile", 400, 0, 500, "", "x"],
                 ["final", 2100, 1000, 2000, "", "あ"])
    assert_nil r[:first_volatile_delay_ms][:median]
    assert_equal 0, r[:first_volatile_delay_ms][:count]
  end

  def test_そのfinalより後に届いたvolatileは初回表示に数えない
    r = eval_tsv("あ",
                 ["volatile", 1600, 0, 500, "", "x"],
                 ["final", 1500, 0, 1000, "", "あ"],
                 ["volatile", 2700, 2200, 2500, "", "x"],
                 ["final", 3200, 2000, 3000, "", "あ"])
    v = r[:first_volatile_delay_ms]
    assert_equal 1, v[:count]
    assert_equal 700, v[:max]
  end

  def test_finalと同時に届いたvolatileは数える
    r = eval_tsv("あ",
                 ["volatile", 1500, 0, 500, "", "x"],
                 ["final", 1500, 0, 1000, "", "あ"])
    assert_equal 1, r[:first_volatile_delay_ms][:count]
  end

  def test_前の発話の暫定を拾わず_finalの始まりの音が最初に出た時刻で測る
    r = eval_tsv("あ",
                 ["volatile", 19_316, 0, 19_300, "", "x"],
                 ["volatile", 20_325, 18_720, 20_300, "", "x"],
                 ["final", 35_679, 18_720, 35_280, "", "あ"])
    v = r[:first_volatile_delay_ms]
    assert_equal 1, v[:count]
    assert_equal 596, v[:max]
  end

  def test_txtの仮説には遅れが無い
    r = eval_txt("あ", "あ")
    assert_nil r[:final_delay_ms]
    assert_nil r[:first_volatile_delay_ms]
  end

  # ---- forced（打ち切りの後のfinish()で出た確定） ----

  def test_forcedの行を含むtsvが読めて字に入る
    r = eval_tsv("あいう",
                 ["final", 1500, 0, 1000, "", "あ"],
                 ["forced", 30_000, 1000, 3000, "", "いう"])
    assert_equal 3, r[:hyp_chars]
    assert_equal 0, r[:deletions]
    assert_in_delta 0.0, r[:cer]
  end

  def test_forcedは時刻順の中でfinalとつながる
    r = eval_tsv("あいう",
                 ["forced", 30_000, 2000, 3000, "", "う"],
                 ["final", 1500, 0, 1000, "", "あ"],
                 ["final", 2500, 1000, 2000, "", "い"])
    assert_in_delta 0.0, r[:cer]
  end

  def test_forcedはfinalの遅れに入らない
    r = eval_tsv("あい",
                 ["final", 1500, 0, 1000, "", "あ"],
                 ["forced", 30_000, 1000, 2000, "", "い"])
    assert_equal 1, r[:final_delay_ms][:count]
    assert_equal 500, r[:final_delay_ms][:max]
  end

  def test_forcedは暫定の初回表示の遅れに入らない
    r = eval_tsv("あい",
                 ["volatile", 700, 1000, 1500, "", "x"],
                 ["forced", 30_000, 1000, 2000, "", "い"])
    assert_equal 0, r[:first_volatile_delay_ms][:count]
  end

  # ---- feed=fast ----

  def test_シャープで始まる行は読み飛ばす
    r = eval_tsv("あ", ["# 何かの注記"], %w[kind received_ms start_ms end_ms speaker text], ["final", 1500, 0, 1000, "", "あ"])
    assert_in_delta 0.0, r[:cer]
    assert_equal 500, r[:final_delay_ms][:max]
  end

  def test_feed_fastのtsvは遅れを出さない
    r = eval_tsv("あ",
                 ["# feed=fast"],
                 %w[kind received_ms start_ms end_ms speaker text],
                 ["volatile", 100, 0, 500, "", "x"],
                 ["final", 1500, 0, 1000, "", "あ"])
    assert_in_delta 0.0, r[:cer]
    assert_nil r[:final_delay_ms]
    assert_nil r[:first_volatile_delay_ms]
    assert_equal "fast-feed", r[:delay_disabled]
  end

  def test_feed_fastでなければ遅れは有効
    r = eval_tsv("あ", ["final", 1500, 0, 1000, "", "あ"])
    assert_nil r[:delay_disabled]
    refute_nil r[:final_delay_ms]
  end

  def test_CLIはfeed_fastのtsvで遅れは無効と1行出す
    rows = tsv(["# feed=fast"], ["final", 1500, 0, 1000, "", "今日は晴れです"])
    with_files("今日は晴れです\n", rows, "tsv") do |rp, hp|
      out, err, st = run_cli("--ref", rp, "--hyp", hp)
      assert st.success?, err
      assert_equal 1, out.lines.count { |l| l.include?("遅れは無効（fast-feed）") }
      refute_match(/final到着の遅れ/, out)
      refute_match(/暫定の初回表示/, out)
    end
  end
  # ---- 話者 ----

  def test_ラベル名が違っても対応すれば話者誤りは0
    r = eval_txt("[A] あいう\n[B] えおか\n", "[X] あいう\n[Y] えおか\n")
    assert_in_delta 0.0, r[:speaker_error_rate]
  end

  def test_入れ替わりは数える
    r = eval_txt("[A] あいう\n[B] えおか\n", "[X] あいう\n[Y] えお\n[X] か\n")
    assert_in_delta 1 / 6.0, r[:speaker_error_rate]
  end

  def test_仮説の話者が1人だけなら対応できない側が誤り
    r = eval_txt("[A] あいう\n[B] えおか\n", "[X] あいうえおか\n")
    assert_in_delta 0.5, r[:speaker_error_rate]
  end

  def test_どちらかに話者が無ければ出さない
    assert_nil eval_txt("[A] あいう\n", "あいう\n")[:speaker_error_rate]
    assert_nil eval_txt("あいう\n", "[X] あいう\n")[:speaker_error_rate]
  end

  def test_欠けた文字は話者の判定に使わない
    r = eval_txt("[A] あいう\n[B] えおか\n", "[X] あう\n[Y] えか\n")
    assert_in_delta 0.0, r[:speaker_error_rate]
  end

  def test_全角のラベルも話者として読む
    r = eval_txt("［Ａ］ あいう\n［Ｂ］ えおか\n", "[X] あいう\n[Y] えおか\n")
    assert_equal 6, r[:ref_chars]
    assert_in_delta 0.0, r[:cer]
    assert_in_delta 0.0, r[:speaker_error_rate]
  end

  def test_先頭のBOMは無視する
    bom = "\uFEFF"
    r = eval_txt("#{bom}[A] あいう\n", "[X] あいう\n")
    assert_equal 3, r[:ref_chars]
    assert_in_delta 0.0, r[:speaker_error_rate]
    r2 = eval_txt("#{bom}# 抜粋\nあいう\n", "あいう")
    assert_in_delta 0.0, r2[:cer]
    r3 = Measure::Score.evaluate("あ", bom + tsv(%w[kind received_ms start_ms end_ms speaker text], ["final", 1, 0, 1, "", "あ"]),
                                 hyp_format: :tsv)
    assert_in_delta 0.0, r3[:cer]
  end

  def test_tsvのspeaker列も使う
    r = eval_tsv("[A] あいう\n[B] えおか\n",
                 ["final", 1000, 0, 900, "s1", "あいう"],
                 ["final", 2000, 1000, 1900, "s2", "えおか"])
    assert_in_delta 0.0, r[:speaker_error_rate]
  end

  # ---- 規模 ----

  def test_2000字どうしでも実用時間で終わる
    rng = Random.new(1)
    alphabet = DISTINCT.chars
    ref = Array.new(2000) { alphabet[rng.rand(alphabet.size)] }.join
    hyp = ref.dup
    200.times { hyp[rng.rand(hyp.size)] = alphabet[rng.rand(alphabet.size)] }
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    r = eval_txt(ref, hyp)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_operator elapsed, :<, 20
    assert_equal 2000, r[:ref_chars]
    assert_operator r[:cer], :<=, 0.1
  end

  # ---- CLI ----

  def run_cli(*args)
    Open3.capture3("ruby", SCORE_RB, *args)
  end

  def with_files(ref, hyp, ext)
    Dir.mktmpdir("measure-score") do |d|
      rp = File.join(d, "ref.txt")
      hp = File.join(d, "hyp.#{ext}")
      File.write(rp, ref)
      File.write(hp, hyp)
      yield rp, hp
    end
  end

  def test_CLIのjsonは同じ値を返す
    with_files("今日は晴れです\n", "今日は晴です\n", "txt") do |rp, hp|
      out, err, st = run_cli("--ref", rp, "--hyp", hp, "--json")
      assert st.success?, err
      j = JSON.parse(out)
      assert_equal 7, j["ref_chars"]
      assert_equal 1, j["deletions"]
      assert_in_delta 1 / 7.0, j["cer"]
    end
  end

  def test_CLIの人向け出力に本文を含めない
    with_files("今日は晴れです\n", "今日は晴です\n", "txt") do |rp, hp|
      out, _, st = run_cli("--ref", rp, "--hyp", hp)
      assert st.success?
      refute_includes out, "晴れ"
      refute_includes out, "今日"
      assert_match(/CER/, out)
    end
  end

  def test_CLIはtsvを拡張子で判別する
    rows = tsv(["final", 1500, 0, 1000, "", "今日は晴れです"])
    with_files("今日は晴れです\n", rows, "tsv") do |rp, hp|
      out, err, st = run_cli("--ref", rp, "--hyp", hp, "--json")
      assert st.success?, err
      assert_equal 500, JSON.parse(out)["final_delay_ms"]["max"]
    end
  end

  def test_不正なtsvのエラーに本文を出さない
    secret = "ひみつの発話本文です"
    # 発話のtxtをtsvとして渡し間違えた形と、数値の列に本文が入った形
    [secret + "\n", "final\t#{secret}\t0\t1\t\t#{secret}\n", "final\t1\t#{secret}\t1\t\t#{secret}\n"].each do |body|
      with_files("あ\n", body, "tsv") do |rp, hp|
        out, err, st = run_cli("--ref", rp, "--hyp", hp)
        refute st.success?
        refute_empty err
        refute_includes out + err, "ひみつ"
        refute_includes out + err, "発話"
        assert_match(/1行目/, err)
      end
    end
  end

  def test_CLIは引数が足りないと使い方を出して失敗する
    _, err, st = run_cli("--ref", "x")
    refute st.success?
    assert_match(/使い方/, err)
  end

  def test_CLIはファイルが無ければ失敗する
    _, err, st = run_cli("--ref", "/nonexistent/ref.txt", "--hyp", "/nonexistent/hyp.txt")
    refute st.success?
    refute_empty err
  end
end
