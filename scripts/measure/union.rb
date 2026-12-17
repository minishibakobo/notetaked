#!/usr/bin/env ruby
# frozen_string_literal: true

# 使い方: ruby scripts/measure/union.rb <name=tsv> <name=tsv> ... [--pivot <name>] [--json]
#
# 正解を作らずに、認識器ごとの欠けを測る。どれかの認識器に出た字は実際に話された字とみなし、
# 字の和集合Uを作って、各認識器がUのうちどれだけを落としたかを数える。
# 出力は数値だけで、本文は出さない。

require "json"
require "optparse"
require_relative "score"

module Measure
  module Union
    class Error < StandardError; end

    # 1字の余分は、表記揺れや置換の端と区別できないので差し込まない。
    MIN_INSERT = 2

    def self.chars_from_tsv(text)
      Score.tsv_chars(Score.parse_tsv(text)).map(&:ch)
    end

    # Uの何字目の手前へ何を差し込むかの組を、後ろから差し込めるよう位置の大きい順で返す。
    def self.extras(ops, hyp)
      out = []
      consumed = 0
      run = []
      flush = lambda do
        out << [consumed, run.dup] if run.size >= MIN_INSERT
        run.clear
      end
      ops.each do |op, ri, hi|
        if op == :ins
          run << hyp[hi]
        else
          flush.call
          consumed = ri + 1
        end
      end
      flush.call
      out.reverse
    end

    def self.grow(union, hyp)
      added = 0
      extras(Score.align(union, hyp), hyp).each do |pos, chars|
        union.insert(pos, *chars)
        added += chars.size
      end
      added
    end

    def self.stats(union, hyp, own)
      ops = Score.align(union, hyp)
      tally = ops.map(&:first).tally
      blocks = Score.gap_blocks(ops)
      missing = tally.fetch(:del, 0)
      {
        u_chars: union.size,
        missing_chars: missing,
        missing_rate: union.empty? ? nil : missing.to_f / union.size,
        long_gap_blocks: blocks.size,
        long_gap_chars: blocks.sum,
        substitutions: tally.fetch(:sub, 0),
        own_chars: own
      }
    end

    # named: {名前 => [字,...]}。pivotの字の並びを土台に、他を引数の順でUへ差し込む。
    def self.build(named, pivot: nil)
      raise Error, "認識器が無い" if named.empty?

      pivot ||= named.keys.first
      raise Error, "pivotの名前が引数に無い: #{pivot}" unless named.key?(pivot)

      union = named.fetch(pivot).dup
      own = Hash.new(0)
      named.each { |name, hyp| own[name] = grow(union, hyp) unless name == pivot }
      engines = named.to_h { |name, hyp| [name, stats(union, hyp, own[name])] }
      { pivot: pivot, union: union, engines: engines }
    end

    def self.report(result)
      result[:engines].map do |name, e|
        rate = e[:missing_rate].nil? ? "-" : format("%.4f", e[:missing_rate])
        "#{name}  U字数 #{e[:u_chars]}  欠け字数 #{e[:missing_chars]}  欠け率 #{rate}  " \
          "#{Score::LONG_GAP}字以上の欠けの塊#{e[:long_gap_blocks]}  計#{e[:long_gap_chars]}字  " \
          "置換字数 #{e[:substitutions]}  自分にだけある字数 #{e[:own_chars]}"
      end.join("\n")
    end

    def self.run(specs, pivot: nil)
      named = {}
      specs.each do |spec|
        name, path = spec.split("=", 2)
        raise Error, "引数は<name=tsv>の形: #{name}" if path.nil? || name.empty?
        raise Error, "名前が重複: #{name}" if named.key?(name)

        named[name] = chars_from_tsv(Score.read_text(path))
      end
      build(named, pivot: pivot)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  opts = { json: false }
  usage = "使い方: ruby scripts/measure/union.rb <name=tsv> <name=tsv> ... [--pivot <name>] [--json]"
  parser = OptionParser.new do |o|
    o.banner = usage
    o.on("--pivot NAME") { |v| opts[:pivot] = v }
    o.on("--json") { opts[:json] = true }
  end
  begin
    parser.parse!(ARGV)
  rescue OptionParser::ParseError => e
    warn "union.rb: #{e.message}"
    warn usage
    exit 2
  end
  if ARGV.empty?
    warn usage
    exit 2
  end
  begin
    result = Measure::Union.run(ARGV, pivot: opts[:pivot])
    if opts[:json]
      puts JSON.generate(pivot: result[:pivot], engines: result[:engines])
    else
      puts Measure::Union.report(result)
    end
  rescue Measure::Union::Error, Measure::Score::Error => e
    warn "union.rb: #{e.message}"
    exit 1
  end
end
