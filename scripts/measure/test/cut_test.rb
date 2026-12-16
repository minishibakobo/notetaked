# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require_relative "../cut"

class CutTest < Minitest::Test
  ANCHOR_MS = 1_700_000_000_000
  CUT_RB = File.expand_path("../cut.rb", __dir__)

  def setup
    @dir = Dir.mktmpdir("measure-cut")
    @out = File.join(@dir, "out.wav")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def write_source(floats, source: "mic", anchor_sample: 0)
    File.binwrite(File.join(@dir, "#{source}.pcm"), floats.pack("e*"))
    meta = File.join(@dir, "#{source}.meta.jsonl")
    File.write(meta, %({"t":"anchor","ms":#{ANCHOR_MS},"sample":#{anchor_sample}}\n{"t":"other","ms":1}\n))
  end

  def read_wav(path = @out)
    bytes = File.binread(path)
    header = bytes.byteslice(0, 44)
    {
      riff: header[0, 4], riff_size: header[4, 4].unpack1("V"), wave: header[8, 4],
      fmt: header[12, 4], fmt_size: header[16, 4].unpack1("V"),
      format: header[20, 2].unpack1("v"), channels: header[22, 2].unpack1("v"),
      rate: header[24, 4].unpack1("V"), byte_rate: header[28, 4].unpack1("V"),
      block_align: header[32, 2].unpack1("v"), bits: header[34, 2].unpack1("v"),
      data: header[36, 4], data_size: header[40, 4].unpack1("V"),
      samples: bytes.byteslice(44, bytes.bytesize - 44).unpack("s<*"), total: bytes.bytesize
    }
  end

  def test_wavのheaderは16kHz_16bit_monoのPCM
    write_source([0.0] * 32)
    Measure::Cut.cut(@dir, "mic", 0, 0.001, @out)
    w = read_wav
    assert_equal "RIFF", w[:riff]
    assert_equal "WAVE", w[:wave]
    assert_equal "fmt ", w[:fmt]
    assert_equal 16, w[:fmt_size]
    assert_equal 1, w[:format]
    assert_equal 1, w[:channels]
    assert_equal 16_000, w[:rate]
    assert_equal 32_000, w[:byte_rate]
    assert_equal 2, w[:block_align]
    assert_equal 16, w[:bits]
    assert_equal "data", w[:data]
    assert_equal 32, w[:data_size]
    assert_equal 36 + 32, w[:riff_size]
    assert_equal 44 + 32, w[:total]
  end

  def test_floatから16bitへの変換は0_5が16384で_1を超えると飽和する
    write_source([0.0, 0.5, -0.5, 1.0, -1.0, 1.5, -2.0, 0.25])
    Measure::Cut.cut(@dir, "mic", 0, 0.0005, @out)
    assert_equal [0, 16_384, -16_384, 32_767, -32_767, 32_767, -32_767, 8_192], read_wav[:samples]
  end

  def test_途中から切ると区間の値だけが入る
    write_source((0...32).map { |k| k / 100.0 })
    Measure::Cut.cut(@dir, "mic", 0.001, 0.0005, @out)
    expected = (16...24).map { |k| (k / 100.0 * 32_767).round }
    assert_equal expected, read_wav[:samples]
  end

  def test_終端をまたぐ半端な区間は残りだけを書く
    write_source((0...24).map { |k| k / 100.0 })
    Measure::Cut.cut(@dir, "mic", 0.001, 0.001, @out)
    w = read_wav
    assert_equal 8, w[:samples].size
    assert_equal 16, w[:data_size]
  end

  def test_終端ちょうどの長さは全部入る
    write_source((0...24).map { |k| k / 100.0 })
    Measure::Cut.cut(@dir, "mic", 0.0005, 0.0010, @out)
    assert_equal 16, read_wav[:samples].size
  end

  def test_開始が終端以降ならエラー
    write_source([0.1] * 24)
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "mic", 0.0015, 0.001, @out) }
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "mic", 10, 1, @out) }
    refute File.exist?(@out), "失敗した時にWAVを残さない"
  end

  def test_負の開始と0以下の長さはエラー
    write_source([0.1] * 24)
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "mic", -1, 0.001, @out) }
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "mic", 0, 0, @out) }
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "mic", 0, -1, @out) }
  end

  def test_pcmが無ければエラー
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "nosuch", 0, 1, @out) }
  end

  def test_返り値は区間先頭のepoch_ms
    write_source([0.0] * 32)
    assert_equal ANCHOR_MS, Measure::Cut.cut(@dir, "mic", 0, 0.001, @out)
    assert_equal ANCHOR_MS + 1, Measure::Cut.cut(@dir, "mic", 0.001, 0.0005, @out)
  end

  def test_epoch_msは秒数を足す
    write_source([0.0] * 16_000 * 2)
    assert_equal ANCHOR_MS + 1_500, Measure::Cut.cut(@dir, "mic", 1.5, 0.1, @out)
  end

  def test_anchorのsampleが0でない時はその分を引く
    write_source([0.0] * 32, anchor_sample: 16)
    assert_equal ANCHOR_MS, Measure::Cut.cut(@dir, "mic", 0.001, 0.0005, @out)
  end

  def test_anchorが無いmetaはエラー
    write_source([0.0] * 32)
    File.write(File.join(@dir, "mic.meta.jsonl"), %({"t":"other","ms":1}\n))
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "mic", 0, 0.001, @out) }
  end

  def test_1行目がstateで2行目がanchorのmetaでも_anchorのmsを出す
    write_source([0.0] * 32)
    File.write(File.join(@dir, "mic.meta.jsonl"),
               %({"ms":1,"state":"retrying","t":"state"}\n{"ms":#{ANCHOR_MS},"sample":0,"t":"anchor"}\n))
    assert_equal ANCHOR_MS + 1, Measure::Cut.cut(@dir, "mic", 0.001, 0.0005, @out)
  end

  def test_metaが無ければエラー
    write_source([0.0] * 32)
    File.delete(File.join(@dir, "mic.meta.jsonl"))
    assert_raises(Measure::Cut::Error) { Measure::Cut.cut(@dir, "mic", 0, 0.001, @out) }
  end

  def test_sourceごとのpcmを読む
    write_source([0.5] * 16, source: "system")
    Measure::Cut.cut(@dir, "system", 0, 0.0005, @out)
    assert_equal [16_384] * 8, read_wav[:samples]
  end

  def test_CLIは標準出力にepoch_msだけを1行で出す
    write_source([0.0] * 32)
    out, err, st = Open3.capture3("ruby", CUT_RB, @dir, "mic", "0.001", "0.0005", @out)
    assert st.success?, err
    assert_equal "#{ANCHOR_MS + 1}\n", out
    assert_equal 8, read_wav[:samples].size
  end

  def test_CLIは失敗したら非0で終わり標準エラーに理由を出す
    write_source([0.0] * 32)
    out, err, st = Open3.capture3("ruby", CUT_RB, @dir, "mic", "99", "1", @out)
    refute st.success?
    assert_equal "", out
    refute_empty err
  end

  def test_CLIは引数の数が違うと使い方を出す
    _, err, st = Open3.capture3("ruby", CUT_RB, @dir)
    refute st.success?
    assert_match(/使い方/, err)
  end
end
