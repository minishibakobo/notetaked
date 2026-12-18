# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "json"
require_relative "../timed"
require_relative "../union"

class TimedTest < Minitest::Test
  TIMED_RB = File.expand_path("../timed.rb", __dir__)

  def seg(id, layer, source, text, start:, end_:, received:)
    { t: "seg", id: id, layer: layer, source: source, text: text,
      start: start, end: end_, received_at: received }
  end

  def rev(id, layer, text)
    r = { t: "revision", segment: id, layer: layer }
    r[:text] = text unless text.nil?
    r
  end

  def jsonl(*recs)
    recs.map { |r| JSON.generate(r) }.join("\n") + "\n"
  end

  def records(*recs)
    Measure::Timed.parse(jsonl(*recs))
  end

  # 本文は実際の発話を使わず、字数が数えやすい仮の文字列にする。
  def fixture
    records(
      { t: "session", id: "s" },
      seg("a1", "L1", "mic", "あいう、えお", start: 1000, end_: 2000, received: 2300),
      seg("a2", "L1", "mic", "かきく", start: 3000, end_: 4000, received: 4900),
      seg("a3", "L1", "mic", "さしす", start: 5000, end_: 6000, received: 6100),
      seg("b1", "L1", "system", "たち", start: 1500, end_: 2500, received: 3500),
      rev("a1", "L2", "L2だけの長い文です"),
      seg("c1", "L3", "mic", "あいう、えお", start: 1000, end_: 2000, received: 9000),
      seg("c2", "L3", "mic", "かきく", start: 3000, end_: 4000, received: 9000),
      seg("c3", "L3", "mic", "さしす", start: 5000, end_: 6000, received: 9000),
      seg("d1", "L3", "system", "たち", start: 1500, end_: 2500, received: 9000),
      rev("c1", "L3", "あいうえおかき"),
      rev("c2", "L3", nil),
      { t: "revision", segment: "c3", layer: "L3", kept: "rejected" },
      { t: "finalized" }
    )
  end

  def test_sourceごとにL1とL3の発話数と字数を数える_字数は正規化後
    s = Measure::Timed.summarize(fixture)
    assert_equal %w[mic system], s.keys
    assert_equal({ utterances: 3, chars: 11 }, s["mic"][:l1]) # 句読点は数えない
    assert_equal({ utterances: 1, chars: 2 }, s["system"][:l1])
    assert_equal({ utterances: 1, chars: 2 }, s["system"][:l3])
  end

  def test_L3はL3の改訂のtextで置き換え_textがnilなら置き換えない
    s = Measure::Timed.summarize(fixture)
    # c1は7字へ置き換え、c2(text無し)とc3(rejected)は元の3字のまま
    assert_equal({ utterances: 3, chars: 7 + 3 + 3 }, s["mic"][:l3])
  end

  def test_L2の改訂はL1にもL3にも当てない
    s = Measure::Timed.summarize(fixture)
    assert_equal 11, s["mic"][:l1][:chars]
  end

  def test_同じsegへの改訂が複数なら後のものが勝つ
    recs = records(
      seg("c1", "L3", "mic", "あ", start: 1, end_: 2, received: 3),
      rev("c1", "L3", "いい"),
      rev("c1", "L3", "ううう")
    )
    assert_equal 3, Measure::Timed.summarize(recs)["mic"][:l3][:chars]
  end

  def test_L1の確定の遅れは中央値と最大_received_atからendを引く
    d = Measure::Timed.summarize(fixture)["mic"][:l1_delay_ms]
    # 300, 900, 100 -> 中央値300、最大900
    assert_equal({ median: 300, max: 900, count: 3 }, d)
    assert_equal 1000, Measure::Timed.summarize(fixture)["system"][:l1_delay_ms][:median]
  end

  def test_遅れの偶数件の中央値は平均になる
    recs = records(
      seg("a", "L1", "mic", "あ", start: 0, end_: 10, received: 110),
      seg("b", "L1", "mic", "い", start: 0, end_: 10, received: 310)
    )
    assert_in_delta 200.0, Measure::Timed.summarize(recs)["mic"][:l1_delay_ms][:median]
  end

  def test_layerが無いsegは旧形式のL1
    recs = records({ t: "seg", id: "x", source: "mic", text: "あいう", start: 0, end: 1, received_at: 2 })
    assert_equal 3, Measure::Timed.summarize(recs)["mic"][:l1][:chars]
  end

  def test_L3が無い収録は発話数0字数0
    recs = records(seg("a", "L1", "watch", "あ", start: 0, end_: 1, received: 2))
    assert_equal({ utterances: 0, chars: 0 }, Measure::Timed.summarize(recs)["watch"][:l3])
  end

  def test_tsvはscoreで読み戻せ_sourceとlayerで分かれ_L3は改訂後の文
    recs = fixture
    rows = Measure::Score.parse_tsv(Measure::Timed.tsv(recs, "L1", "mic"))
    assert_equal 3, rows.size
    assert_equal %w[final], rows.map(&:kind).uniq
    assert_equal [1000, 2000, 2300], [rows[0].start_ms, rows[0].end_ms, rows[0].received_ms]
    assert_equal 11, Measure::Score.tsv_chars(rows).size

    l3 = Measure::Score.parse_tsv(Measure::Timed.tsv(recs, "L3", "mic"))
    assert_equal 13, Measure::Score.tsv_chars(l3).size
    assert_equal 2, Measure::Score.tsv_chars(Measure::Score.parse_tsv(Measure::Timed.tsv(recs, "L1", "system"))).size
  end

  def test_本文のタブと改行はtsvの行を壊さない
    recs = records(seg("a", "L1", "mic", "あ\tい\nう", start: 0, end_: 1, received: 2))
    rows = Measure::Score.parse_tsv(Measure::Timed.tsv(recs, "L1", "mic"))
    assert_equal 1, rows.size
    assert_equal 3, Measure::Score.tsv_chars(rows).size
  end

  def test_tsvはunion_rbでL1とL3を比べられる
    recs = records(
      seg("a", "L1", "mic", "あいうえおかきくけこ", start: 0, end_: 10, received: 20),
      seg("c", "L3", "mic", "あいうえおかきくけこさしすせそ", start: 0, end_: 10, received: 90)
    )
    named = {
      "L1" => Measure::Union.chars_from_tsv(Measure::Timed.tsv(recs, "L1", "mic")),
      "L3" => Measure::Union.chars_from_tsv(Measure::Timed.tsv(recs, "L3", "mic"))
    }
    e = Measure::Union.build(named, pivot: "L3")[:engines]
    assert_equal 15, e["L1"][:u_chars]
    assert_equal 5, e["L1"][:missing_chars]
    assert_equal 0, e["L3"][:missing_chars]
  end

  def vol(at, source: "mic", chars: 3)
    { at: at, source: source, chars: chars }
  end

  def volatiles(*recs)
    Measure::Timed.parse_volatile(jsonl(*recs))
  end

  # 発話ごとに最初の暫定は1回だけ。確定の到着で区切る。
  def test_最初の文字までの時間は_前の確定の到着より後で自分の到着以下の最初のatからstartを引く
    recs = records(
      seg("a1", "L1", "mic", "あ", start: 1000, end_: 2000, received: 2300),
      seg("a2", "L1", "mic", "い", start: 3000, end_: 4000, received: 4900),
      seg("a3", "L1", "mic", "う", start: 5000, end_: 6000, received: 6100)
    )
    v = volatiles(vol(1400), vol(1800), vol(3700), vol(5100))
    f = Measure::Timed.first_char_stats(recs, v, "mic")
    # a1: 1400-1000=400 / a2: 前の到着2300より後の最初は3700 -> 700 / a3: 4900より後の最初は5100 -> 100
    assert_equal({ median: 400, max: 700, count: 3, missing: 0, discarded: 0 }, f)
  end

  def test_該当するatが無いsegは数えず_件数だけ別に出す
    recs = records(
      seg("a1", "L1", "mic", "あ", start: 1000, end_: 2000, received: 2300),
      seg("a2", "L1", "mic", "い", start: 3000, end_: 4000, received: 4900)
    )
    # 2つ目のatは1つ目のsegの到着(2300)以下なので、a2の窓(2300超4900以下)には入らない
    f = Measure::Timed.first_char_stats(recs, volatiles(vol(1500), vol(2300)), "mic")
    assert_equal({ median: 500, max: 500, count: 1, missing: 1, discarded: 0 }, f)
  end

  def test_startより前のatは候補にせず_捨てた件数に入れる
    recs = records(
      seg("a1", "L1", "mic", "あ", start: 1000, end_: 2000, received: 2300),
      seg("a2", "L1", "mic", "い", start: 3000, end_: 4000, received: 4900)
    )
    # 2500は発話にならなかった暫定で、a2の窓(2300超4900以下)に入るがa2のstart(3000)より前
    f = Measure::Timed.first_char_stats(recs, volatiles(vol(1400), vol(2500), vol(3300)), "mic")
    assert_equal({ median: 350, max: 400, count: 2, missing: 0, discarded: 1 }, f)
  end

  def test_捨てた後に候補が無ければ数えなかった件数に入る
    recs = records(seg("a1", "L1", "mic", "あ", start: 1000, end_: 2000, received: 2300))
    f = Measure::Timed.first_char_stats(recs, volatiles(vol(500)), "mic")
    assert_equal({ median: nil, max: nil, count: 0, missing: 1, discarded: 1 }, f)
    f = Measure::Timed.first_char_stats(recs, volatiles(vol(1500), vol(1900)), "mic")
    assert_equal 500, f[:median]
  end

  def test_同じreceived_atのsegはstart順に並べて窓を決める
    # 入力順はstartの遅い方が先。start順(a1, a2)に並べると、a1の窓が(なし,300]、a2の窓は空になる
    recs = records(
      seg("a2", "L1", "mic", "い", start: 200, end_: 290, received: 300),
      seg("a1", "L1", "mic", "あ", start: 0, end_: 100, received: 300)
    )
    f = Measure::Timed.first_char_stats(recs, volatiles(vol(50)), "mic")
    assert_equal({ median: 50, max: 50, count: 1, missing: 1, discarded: 0 }, f)
  end

  def test_startが整数でないsegは除き_落ちない
    recs = records(
      { t: "seg", id: "x", layer: "L1", source: "mic", text: "あ", end: 1, received_at: 300 },
      { t: "seg", id: "y", layer: "L1", source: "mic", text: "あ", start: "0", end: 1, received_at: 300 },
      seg("a1", "L1", "mic", "あ", start: 0, end_: 100, received: 300)
    )
    f = Measure::Timed.first_char_stats(recs, volatiles(vol(40)), "mic")
    assert_equal({ median: 40, max: 40, count: 1, missing: 0, discarded: 0 }, f)
  end

  def test_最初の文字までの時間はsourceごとに分け_atはsourceで絞る
    recs = records(
      seg("a1", "L1", "mic", "あ", start: 1000, end_: 2000, received: 2300),
      seg("b1", "L1", "system", "い", start: 1000, end_: 2000, received: 2300)
    )
    v = volatiles(vol(1200, source: "mic"), vol(1900, source: "system"))
    assert_equal 200, Measure::Timed.first_char_stats(recs, v, "mic")[:median]
    assert_equal 900, Measure::Timed.first_char_stats(recs, v, "system")[:median]
  end

  def test_偶数件の最初の文字までの時間の中央値は平均になる
    recs = records(
      seg("a1", "L1", "mic", "あ", start: 0, end_: 10, received: 100),
      seg("a2", "L1", "mic", "い", start: 200, end_: 210, received: 300)
    )
    f = Measure::Timed.first_char_stats(recs, volatiles(vol(50), vol(250)), "mic")
    assert_in_delta 50.0, f[:median]
    assert_equal 2, f[:count]
  end

  def test_CLIのvolatileは数字だけを出す
    secret = "ひみつの発話本文"
    with_file(jsonl(seg("a", "L1", "mic", secret, start: 1000, end_: 2000, received: 2300))) do |path|
      File.write("#{path}.vol", jsonl(vol(1400)))
      out, err, st = run_cli(path, "--volatile", "#{path}.vol")
      assert st.success?, err
      refute_includes out, "ひみつ"
      assert_match(/mic  最初の文字までの時間ms\(at-start\) 中央値400 最大400 件数1 数えなかった件数0 startより前で捨てたat件数0/, out)
    end
  end

  def test_CLIはvolatileとtsvの同時指定とtsvなしのsourceを使い方のエラーにする
    with_file(jsonl(seg("a", "L1", "mic", "あ", start: 0, end_: 1, received: 2))) do |path|
      [["--volatile", "#{path}.vol", "--tsv", "L1", "--source", "mic"], ["--source", "mic"]].each do |args|
        out, err, st = run_cli(path, *args)
        refute st.success?
        assert_match(/使い方/, err)
        assert_empty out
      end
    end
  end

  def test_不正なvolatileのエラーに本文を出さない
    with_file(jsonl(seg("a", "L1", "mic", "あ", start: 0, end_: 1, received: 2))) do |path|
      File.write("#{path}.vol", "ひみつの発話本文です\n")
      out, err, st = run_cli(path, "--volatile", "#{path}.vol")
      refute st.success?
      refute_includes out + err, "ひみつ"
      assert_match(/1行目/, err)
    end
  end

  def run_cli(*args)
    Open3.capture3("ruby", TIMED_RB, *args)
  end

  def with_file(content)
    Dir.mktmpdir("measure-timed") do |d|
      path = File.join(d, "x.timed.jsonl")
      File.write(path, content)
      yield path
    end
  end

  def test_CLIは数字だけを出し本文を出さない
    secret = "ひみつの発話本文"
    with_file(jsonl(seg("a", "L1", "mic", secret, start: 0, end_: 1, received: 2))) do |path|
      out, err, st = run_cli(path)
      assert st.success?, err
      refute_includes out, "ひみつ"
      assert_match(/mic  L1 発話数 1 字数 8/, out)
    end
  end

  def test_CLIのtsvは標準出力へ書く
    with_file(jsonl(seg("a", "L1", "mic", "あい", start: 0, end_: 1, received: 2))) do |path|
      out, err, st = run_cli(path, "--tsv", "L1", "--source", "mic")
      assert st.success?, err
      assert_equal "final\t2\t0\t1\t\tあい\n", out
    end
  end

  def test_CLIは引数が足りなければ使い方を出して失敗する
    _, err, st = run_cli
    refute st.success?
    assert_match(/使い方/, err)
    with_file("") do |path|
      _, err2, st2 = run_cli(path, "--tsv", "L2", "--source", "mic")
      refute st2.success?
      assert_match(/使い方/, err2)
    end
  end

  def test_不正なjsonlのエラーに本文を出さない
    with_file("ひみつの発話本文です\n") do |path|
      out, err, st = run_cli(path)
      refute st.success?
      refute_includes out + err, "ひみつ"
      assert_match(/1行目/, err)
    end
  end
end
