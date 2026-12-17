# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "open3"
require "json"
require_relative "../union"

class UnionTest < Minitest::Test
  UNION_RB = File.expand_path("../union.rb", __dir__)
  # 全部ちがう字を5字ずつ。部分列を作れば整列の結果が一意に決まる。
  P = "あいうえお"
  Q = "かきくけこ"
  X = "さしすせそ"
  Y = "たちつてと"
  Z = "なにぬねの"
  W = "はひふへほ"

  def build(named, pivot: nil)
    Measure::Union.build(named.transform_values(&:chars), pivot: pivot)
  end

  def tsv(*rows)
    rows.map { |r| r.join("\t") }.join("\n") + "\n"
  end

  def test_別々の所を落とした2つのUは両方を含み_欠けは相手にだけある字数と一致する
    a = P + Q + X + Y + Z
    b = P + Q + Y + Z + W
    r = build({ "a" => a, "b" => b })
    assert_equal P + Q + X + Y + Z + W, r[:union].join
    assert_equal 30, r[:engines]["a"][:u_chars]
    assert_equal W.size, r[:engines]["a"][:missing_chars]
    assert_equal r[:engines]["b"][:own_chars], r[:engines]["a"][:missing_chars]
    assert_equal X.size, r[:engines]["b"][:missing_chars]
    assert_equal 0, r[:engines]["a"][:own_chars]
  end

  def test_欠け率は欠けをUの字数で割る
    r = build({ "a" => P + Q + X + Y + Z, "b" => P + Q + Y + Z + W })
    assert_in_delta 5 / 30.0, r[:engines]["a"][:missing_rate]
  end

  def test_10字以上の欠けは塊として数える
    long = P + Q
    r = build({ "a" => long + X + Y, "b" => X + Y, "c" => long + X + Y })
    assert_equal [1, 10], r[:engines]["b"].values_at(:long_gap_blocks, :long_gap_chars)
    assert_equal [0, 0], r[:engines]["a"].values_at(:long_gap_blocks, :long_gap_chars)
  end

  def test_1字の余分はUへ差し込まない
    r = build({ "a" => P, "b" => "あいうかえお" })
    assert_equal P, r[:union].join
    assert_equal 0, r[:engines]["b"][:own_chars]
    assert_equal 0, r[:engines]["b"][:missing_chars]
  end

  def test_2字の余分は差し込む
    r = build({ "a" => P, "b" => "あいうかきえお" })
    assert_equal "あいうかきえお", r[:union].join
    assert_equal 2, r[:engines]["b"][:own_chars]
    assert_equal 2, r[:engines]["a"][:missing_chars]
  end

  def test_全員同じならUは同じで欠けは0
    r = build({ "a" => P + Q, "b" => P + Q, "c" => P + Q })
    assert_equal P + Q, r[:union].join
    r[:engines].each_value do |e|
      assert_equal [10, 0, 0, 0, 0], e.values_at(:u_chars, :missing_chars, :own_chars, :substitutions, :long_gap_blocks)
    end
  end

  def test_pivotが一番短くても正しく増える
    r = build({ "a" => P, "b" => P + Q + X })
    assert_equal P + Q + X, r[:union].join
    assert_equal 10, r[:engines]["a"][:missing_chars]
    assert_equal 10, r[:engines]["b"][:own_chars]
  end

  def test_先頭への差し込み
    r = build({ "a" => Q, "b" => P + Q })
    assert_equal P + Q, r[:union].join
  end

  def test_先頭_途中_末尾の3か所の余分がそれぞれ正しい位置へ入る
    r = build({ "a" => P + Q, "b" => X + P + Y + Q + Z })
    assert_equal X + P + Y + Q + Z, r[:union].join
    assert_equal 15, r[:engines]["b"][:own_chars]
    assert_equal 15, r[:engines]["a"][:missing_chars]
  end

  def test_pivotの指定で土台が変わる
    r = build({ "a" => P + Q + X + Y + Z, "b" => P + Q + Y + Z + W }, pivot: "b")
    assert_equal 5, r[:engines]["a"][:own_chars]
    assert_equal 0, r[:engines]["b"][:own_chars]
    assert_equal 5, r[:engines]["b"][:missing_chars]
  end

  def test_置換は欠けに数えず参考として数える
    r = build({ "a" => P + Q, "b" => P + "かきさけこ" })
    assert_equal 1, r[:engines]["b"][:substitutions]
    assert_equal 0, r[:engines]["b"][:missing_chars]
  end

  def test_pivotが引数に無ければ失敗する
    assert_raises(Measure::Union::Error) { build({ "a" => P }, pivot: "z") }
  end

  def test_tsvはfinalとforcedだけを字にする
    text = tsv(["# feed=fast"], %w[kind received_ms start_ms end_ms speaker text],
               ["final", 100, 0, 90, "", "あい"], ["volatile", 50, 100, 190, "", "うえ"],
               ["forced", 400, 200, 290, "", "お、か"])
    assert_equal %w[あ い お か], Measure::Union.chars_from_tsv(text)
  end

  # ---- CLI ----

  def run_cli(*args)
    Open3.capture3("ruby", UNION_RB, *args)
  end

  def with_tsvs(named)
    Dir.mktmpdir("measure-union") do |d|
      args = named.map do |name, rows|
        path = File.join(d, "#{name}.tsv")
        File.write(path, tsv(*rows))
        "#{name}=#{path}"
      end
      yield args
    end
  end

  def rows_of(text)
    [["final", 1, 0, 1, "", text]]
  end

  def test_CLIのjsonはengineごとの値を返す
    with_tsvs("a" => rows_of(P + Q + X + Y + Z), "b" => rows_of(P + Q + Y + Z + W)) do |args|
      out, err, st = run_cli(*args, "--json")
      assert st.success?, err
      j = JSON.parse(out)
      assert_equal "a", j["pivot"]
      assert_equal 30, j["engines"]["a"]["u_chars"]
      assert_equal 5, j["engines"]["b"]["own_chars"]
    end
  end

  def test_CLIの人向け出力に本文を含めない
    with_tsvs("a" => rows_of(P + Q + X), "b" => rows_of(P + Q)) do |args|
      out, err, st = run_cli(*args)
      assert st.success?, err
      refute_includes out + err, P
      refute_includes out + err, Q
      assert_match(/U字数/, out)
      assert_match(/a\b/, out)
    end
  end

  def test_CLIは_pivotを指定できる
    with_tsvs("a" => rows_of(P), "b" => rows_of(P + Q)) do |args|
      out, err, st = run_cli(*args, "--pivot", "b", "--json")
      assert st.success?, err
      j = JSON.parse(out)
      assert_equal "b", j["pivot"]
      assert_equal 0, j["engines"]["b"]["own_chars"]
      assert_equal 5, j["engines"]["a"]["missing_chars"]
    end
  end

  def test_CLIは引数が足りないと使い方を出して失敗する
    _, err, st = run_cli
    refute st.success?
    assert_match(/使い方/, err)
  end

  def test_CLIはpivotが無い名前なら失敗する
    with_tsvs("a" => rows_of(P)) do |args|
      _, err, st = run_cli(*args, "--pivot", "zz")
      refute st.success?
      refute_empty err
    end
  end

  def test_CLIはファイルが無ければ失敗する
    _, err, st = run_cli("a=/nonexistent/a.tsv")
    refute st.success?
    refute_empty err
  end

  def test_不正なtsvのエラーに本文を出さない
    secret = "ひみつの発話本文です"
    Dir.mktmpdir("measure-union") do |d|
      path = File.join(d, "a.tsv")
      File.write(path, secret + "\n")
      out, err, st = run_cli("a=#{path}")
      refute st.success?
      refute_includes out + err, "ひみつ"
      assert_match(/1行目/, err)
    end
  end
end
