#!/usr/bin/env ruby
# frozen_string_literal: true

# 使い方:
#   ruby scripts/measure/timed.rb <prefix>.timed.jsonl
#   ruby scripts/measure/timed.rb <prefix>.timed.jsonl --volatile <volatile-prefix.jsonl>
#   ruby scripts/measure/timed.rb <prefix>.timed.jsonl --tsv <L1|L3> --source <mic|system|watch> > out.tsv
#
# 収録のtimed.jsonlから、実機検証の合否に使う数字を出す。sourceごとに、L1とL3の発話数・字数と、
# L1の確定の遅れ(received_at - end)。--volatileは、各発話の最初の暫定が出た時刻の記録
# (1行1JSONの{"at": epoch ms, "source": ..., "chars": 字数})を読み、最初の文字までの時間を出す。--tsvはunion.rbが読めるtsvへ書き出す。
# 集計の出力は数値だけで、本文は出さない。例外は--tsvで、union.rbへ渡すため本文を含む(ファイルへ書く)。

require "json"
require "optparse"
require_relative "score"

module Measure
  module Timed
    class Error < StandardError; end

    LAYERS = %w[L1 L3].freeze
    SOURCE_ORDER = %w[mic system watch].freeze

    # 読めない行の中身は発話の本文を含みうるので、エラー文には行番号だけを入れる。
    def self.parse(text)
      records = []
      Score.strip_bom(text).each_line.with_index do |raw, i|
        line = raw.strip
        next if line.empty?

        begin
          rec = JSON.parse(line)
        rescue JSON::ParserError
          raise Error, "jsonlの#{i + 1}行目を読めない"
        end
        raise Error, "jsonlの#{i + 1}行目がobjectでない" unless rec.is_a?(Hash)

        records << rec
      end
      records
    end

    # layerが無いsegは旧形式のL1。
    def self.layer_of(seg)
      seg["layer"] || "L1"
    end

    def self.segments(records, layer)
      records.select { |r| r["t"] == "seg" && layer_of(r) == layer }
    end

    # L3の二段目は、textがあればそのsegの文を置き換える。textがnil(不採用)なら置き換えない。
    # 同じsegへの改訂が複数なら、後に書かれたものが勝つ。L1はライブの文そのままを使うので改訂を当てない。
    def self.text_of(records, layer)
      revised = {}
      if layer == "L3"
        records.each do |r|
          next unless r["t"] == "revision" && r["layer"] == "L3" && r["text"].is_a?(String)

          revised[r["segment"].to_s.downcase] = r["text"]
        end
      end
      lambda do |seg|
        revised.fetch(seg["id"].to_s.downcase) { seg["text"].to_s }
      end
    end

    def self.sources(records)
      found = records.select { |r| r["t"] == "seg" }.map { |r| r["source"].to_s }.uniq
      found.sort_by { |s| [SOURCE_ORDER.index(s) || SOURCE_ORDER.size, s] }
    end

    def self.layer_stats(records, layer, source)
      text = text_of(records, layer)
      segs = segments(records, layer).select { |s| s["source"] == source }
      { utterances: segs.size, chars: segs.sum { |s| Score.normalize(text.call(s)).size } }
    end

    def self.delay_stats(records, source)
      d = segments(records, "L1").select { |s| s["source"] == source }.filter_map do |s|
        s["received_at"] - s["end"] if s["received_at"].is_a?(Integer) && s["end"].is_a?(Integer)
      end
      { median: Score.median(d), max: d.max, count: d.size }
    end

    # segのstartはデバイス時計のepoch ms(Segmentの定義)で、volatileの`at`も同じ壁時計なので換算しない。
    # 暫定の`at`は発話ごとに1回だけ書かれ、L1の確定が出るたびに区切られる。なのでsegごとに、
    # 1つ前の確定の到着より後で自分の確定の到着以下の最初の`at`を、そのsegの最初の暫定とみなす。
    # 該当が無いsegは遅れを作れないので数えず、件数だけ別に出す。同じreceived_atはstart順に並べて決める。
    def self.parse_volatile(text)
      Score.strip_bom(text).each_line.with_index.filter_map do |raw, i|
        line = raw.strip
        next if line.empty?

        begin
          rec = JSON.parse(line)
        rescue JSON::ParserError
          raise Error, "volatileの#{i + 1}行目を読めない"
        end
        raise Error, "volatileの#{i + 1}行目に整数のatが無い" unless rec.is_a?(Hash) && rec["at"].is_a?(Integer)

        rec
      end
    end

    # 窓に入った`at`のうち、segのstartより前のものは候補にしない。発話にならず消えた暫定(前の発話の時刻)が
    # 次の発話の窓に入ると、at-startが負や不当に小さくなり合格側へ偏るため。捨てた件数は別に出す。
    def self.first_char_stats(records, volatiles, source)
      ats = volatiles.select { |v| v["source"] == source && v["at"].is_a?(Integer) }.map { |v| v["at"] }.sort
      segs = segments(records, "L1").select do |s|
        s["source"] == source && s["received_at"].is_a?(Integer) && s["start"].is_a?(Integer)
      end
      prev = nil
      d = []
      missing = 0
      discarded = 0
      segs.sort_by { |s| [s["received_at"], s["start"]] }.each do |s|
        window = ats.select { |a| (prev.nil? || a > prev) && a <= s["received_at"] }
        usable, early = window.partition { |a| a >= s["start"] }
        discarded += early.size
        usable.empty? ? missing += 1 : d << (usable.first - s["start"])
        prev = s["received_at"]
      end
      { median: Score.median(d), max: d.max, count: d.size, missing: missing, discarded: discarded }
    end

    def self.first_char_report(records, volatiles)
      sources(records).map do |source|
        f = first_char_stats(records, volatiles, source)
        "#{source}  最初の文字までの時間ms(at-start) 中央値#{Score.fmt(f[:median], 1)} 最大#{Score.fmt(f[:max])} " \
          "件数#{f[:count]} 数えなかった件数#{f[:missing]} startより前で捨てたat件数#{f[:discarded]}"
      end.join("\n")
    end

    def self.summarize(records)
      sources(records).to_h do |source|
        [source, {
          l1: layer_stats(records, "L1", source),
          l3: layer_stats(records, "L3", source),
          l1_delay_ms: delay_stats(records, source)
        }]
      end
    end

    # start・end・received_atはデバイス時計のepoch msで、union.rbは順序と字しか使わないので原点はそのまま書く。
    # タブと改行はtsvの列と行を壊すので空白にする。
    def self.tsv(records, layer, source)
      text = text_of(records, layer)
      segments(records, layer).select { |s| s["source"] == source }.map do |s|
        body = text.call(s).gsub(/[\t\r\n]/, " ")
        ["final", s["received_at"] || s["end"], s["start"], s["end"], "", body].join("\t")
      end.join("\n").then { |t| t.empty? ? t : "#{t}\n" }
    end

    def self.report(summary)
      summary.map do |source, s|
        d = s[:l1_delay_ms]
        "#{source}  L1 発話数 #{s[:l1][:utterances]} 字数 #{s[:l1][:chars]}  " \
          "L3 発話数 #{s[:l3][:utterances]} 字数 #{s[:l3][:chars]}  " \
          "L1確定の遅れms(received_at-end) 中央値#{Score.fmt(d[:median], 1)} 最大#{Score.fmt(d[:max])} 件数#{d[:count]}"
      end.join("\n")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  opts = {}
  usage = "使い方: ruby scripts/measure/timed.rb <prefix>.timed.jsonl [--volatile <volatile-prefix.jsonl>] [--tsv <L1|L3> --source <mic|system|watch>]"
  parser = OptionParser.new do |o|
    o.banner = usage
    o.on("--volatile PATH") { |v| opts[:volatile] = v }
    o.on("--tsv LAYER") { |v| opts[:tsv] = v }
    o.on("--source SOURCE") { |v| opts[:source] = v }
  end
  begin
    parser.parse!(ARGV)
  rescue OptionParser::ParseError => e
    warn "timed.rb: #{e.message}"
    warn usage
    exit 2
  end
  if ARGV.size != 1 || (opts[:volatile] && opts[:tsv]) || (opts[:source] && !opts[:tsv]) || (opts[:tsv] && !Measure::Timed::LAYERS.include?(opts[:tsv])) ||
     (opts[:tsv] && !Measure::Timed::SOURCE_ORDER.include?(opts[:source]))
    warn usage
    exit 2
  end
  begin
    records = Measure::Timed.parse(Measure::Score.read_text(ARGV[0]))
    if opts[:volatile]
      puts Measure::Timed.report(Measure::Timed.summarize(records))
      volatiles = Measure::Timed.parse_volatile(Measure::Score.read_text(opts[:volatile]))
      puts Measure::Timed.first_char_report(records, volatiles)
    elsif opts[:tsv]
      print Measure::Timed.tsv(records, opts[:tsv], opts[:source])
    else
      puts Measure::Timed.report(Measure::Timed.summarize(records))
    end
  rescue Measure::Timed::Error, Measure::Score::Error => e
    warn "timed.rb: #{e.message}"
    exit 1
  end
end
