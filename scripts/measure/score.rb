#!/usr/bin/env ruby
# frozen_string_literal: true

# 使い方: ruby scripts/measure/score.rb --ref <正解.txt> --hyp <仮説.txt|仮説.tsv> [--json]
#
# 正解(人が聞き取って直した文字)に対して、認識器の出力を文字単位で採点する。
# 出力は数値だけで、本文は出さない。

require "json"
require "optparse"

module Measure
  module Score
    class Error < StandardError; end

    LONG_GAP = 10
    UNINTELLIGIBLE = "〓"
    SPEAKER_LABEL = /\A\[([^\]]+)\][ \t]*/
    TSV_COLUMNS = %w[kind received_ms start_ms end_ms speaker text].freeze

    Utterance = Struct.new(:speaker, :text)
    Row = Struct.new(:kind, :received_ms, :start_ms, :end_ms, :speaker, :text, :index)
    Char = Struct.new(:ch, :speaker)

    # 〓はSymbol(So)だが、聞き取れない所の印として1字に数えるので残す。
    # 漢数字と算用数字は寄せない。寄せると別の誤りを隠すため。
    def self.normalize(text)
      text.unicode_normalize(:nfkc).gsub(/[\p{Z}\s\p{P}\p{S}]/) { |c| c == UNINTELLIGIBLE ? c : "" }
    end

    # エディタが付けるBOMは、先頭行のラベルやコメントの判定を外すので読む前に除く。
    def self.strip_bom(text)
      text.delete_prefix("\uFEFF")
    end

    def self.parse_utterances(text)
      strip_bom(text).each_line.filter_map do |raw|
        line = raw.strip
        next if line.empty? || line.start_with?("#")

        # 全角の［Ａ］も読むため、ラベルの判定はNFKCの後。本文の正規化は後段で同じことをする。
        line = line.unicode_normalize(:nfkc)
        speaker = nil
        if (m = line.match(SPEAKER_LABEL))
          speaker = m[1]
          line = m.post_match
        end
        Utterance.new(speaker, line)
      end
    end

    # bench --fast-feedのtsvは先頭に`# feed=fast`を持つ。到着が実時間でないので遅れの値にならない
    def self.fast_feed?(text)
      strip_bom(text).each_line.any? { |l| l.chomp == "# feed=fast" }
    end

    def self.parse_tsv(text)
      rows = []
      strip_bom(text).each_line.with_index do |raw, i|
        line = raw.chomp
        next if line.strip.empty? || line.start_with?("#")

        cols = line.split("\t", 6)
        next if cols[0] == TSV_COLUMNS[0] && cols[1] == TSV_COLUMNS[1]

        # 読めない行の値は、取り違えた本文が混じりうるのでエラー文に入れない。
        unless cols.size >= 5 && %w[final volatile forced].include?(cols[0])
          raise Error, "tsvの#{i + 1}行目を読めない (列数#{cols.size})"
        end

        nums = cols[1, 3].map do |c|
          Integer(c)
        rescue ArgumentError
          raise Error, "tsvの#{i + 1}行目の時刻の列が整数でない"
        end
        rows << Row.new(cols[0], *nums, cols[4].to_s.empty? ? nil : cols[4], cols[5].to_s, rows.size)
      end
      rows
    end

    def self.chars_of(utterances)
      utterances.flat_map do |u|
        normalize(u.text).chars.map { |c| Char.new(c, u.speaker) }
      end
    end

    # 戻り値は :match / :sub / :del(正解にあって仮説に無い) / :ins(仮説だけにある) の
    # 列と、各opが指す正解・仮説の添字の対。バックトレースの引き分けでは欠けを最優先する。
    # 一致を先に選ぶと、欠けの内側の字が仮説の隣の字と偶然同じ時に欠けが割れ、
    # 10字以上の塊が静かに少なく数えられるため(D/I/Sの合計は変わらない)。
    def self.align(ref, hyp)
      n = ref.size
      m = hyp.size
      prev = (0..m).to_a
      rows = [prev]
      (1..n).each do |i|
        cur = Array.new(m + 1)
        cur[0] = i
        ri = ref[i - 1]
        (1..m).each do |j|
          diag = prev[j - 1] + (ri == hyp[j - 1] ? 0 : 1)
          del = prev[j] + 1
          ins = cur[j - 1] + 1
          cur[j] = diag < del ? (diag < ins ? diag : ins) : (del < ins ? del : ins)
        end
        rows << cur
        prev = cur
      end

      ops = []
      i = n
      j = m
      while i.positive? || j.positive?
        if i.positive? && rows[i][j] == rows[i - 1][j] + 1
          ops << [:del, i - 1, nil]
          i -= 1
        elsif i.positive? && j.positive? && rows[i][j] == rows[i - 1][j - 1] + (ref[i - 1] == hyp[j - 1] ? 0 : 1)
          ops << [ref[i - 1] == hyp[j - 1] ? :match : :sub, i - 1, j - 1]
          i -= 1
          j -= 1
        else
          ops << [:ins, nil, j - 1]
          j -= 1
        end
      end
      ops.reverse
    end

    def self.gap_blocks(ops)
      blocks = []
      run = 0
      ops.each do |op, _, _|
        if op == :del
          run += 1
        else
          blocks << run if run.positive?
          run = 0
        end
      end
      blocks << run if run.positive?
      blocks.select { |len| len >= LONG_GAP }
    end

    def self.median(values)
      return nil if values.empty?

      s = values.sort
      mid = s.size / 2
      s.size.odd? ? s[mid] : (s[mid - 1] + s[mid]) / 2.0
    end

    # 最近順位法。標本が少ない時に補間で存在しない値を作らないため。
    def self.percentile(values, pct)
      return nil if values.empty?

      s = values.sort
      s[[(pct / 100.0 * s.size).ceil, 1].max - 1]
    end

    def self.final_delay(rows)
      d = rows.select { |r| r.kind == "final" }.map { |r| r.received_ms - r.end_ms }
      return { median: nil, p90: nil, max: nil, count: 0 } if d.empty?

      { median: median(d), p90: percentile(d, 90), max: d.max, count: d.size }
    end

    # finalの始まりより後の音声をすでに含む暫定(end_ms > start_ms)のうち、最も早く届いたものを使う。
    # 前の発話の暫定は範囲が次のfinalの始まりにかかるので、その暫定自身の始まりから測ると過大になる。
    def self.first_volatile_delay(rows)
      volatiles = rows.select { |r| r.kind == "volatile" }.sort_by { |r| [r.received_ms, r.index] }
      d = rows.select { |r| r.kind == "final" }.filter_map do |f|
        # finalより後に届いた暫定は「初回表示」ではないので数えない。
        v = volatiles.find { |x| x.received_ms <= f.received_ms && x.end_ms > f.start_ms }
        v && (v.received_ms - f.start_ms)
      end
      { median: median(d), max: d.max, count: d.size }
    end

    # 正解の話者ごとに、重なった文字が最も多い仮説の話者へ貪欲に写す(重複不可)。
    def self.speaker_error_rate(pairs)
      return nil if pairs.empty?

      counts = Hash.new(0)
      pairs.each { |r, h| counts[[r, h]] += 1 }
      mapping = {}
      used = {}
      counts.sort_by.with_index { |(k, c), i| [-c, i] }.each do |(r, h), _|
        next if mapping.key?(r) || used.key?(h)

        mapping[r] = h
        used[h] = true
      end
      wrong = pairs.count { |r, h| mapping[r] != h }
      wrong.to_f / pairs.size
    end

    # forcedも認識した語なので字には入れる（除くと欠けに数える）。遅れの統計にだけ入れない
    def self.tsv_chars(rows)
      finals = rows.select { |r| %w[final forced].include?(r.kind) }.sort_by { |r| [r.start_ms, r.end_ms, r.index] }
      chars_of(finals.map { |r| Utterance.new(r.speaker, r.text) })
    end

    def self.evaluate(ref_text, hyp_text, hyp_format:)
      ref_chars = chars_of(parse_utterances(ref_text))
      rows = nil
      delay_disabled = nil
      hyp_chars =
        if hyp_format == :tsv
          rows = parse_tsv(hyp_text)
          delay_disabled = "fast-feed" if fast_feed?(hyp_text)
          tsv_chars(rows)
        else
          chars_of(parse_utterances(hyp_text))
        end

      ops = align(ref_chars.map(&:ch), hyp_chars.map(&:ch))
      tally = ops.map(&:first).tally
      d = tally.fetch(:del, 0)
      i = tally.fetch(:ins, 0)
      s = tally.fetch(:sub, 0)
      blocks = gap_blocks(ops)

      pairs = []
      if ref_chars.any?(&:speaker) && hyp_chars.any?(&:speaker)
        ops.each do |op, ri, hi|
          next unless op == :match

          r = ref_chars[ri].speaker
          h = hyp_chars[hi].speaker
          pairs << [r, h] if r && h
        end
      end

      {
        ref_chars: ref_chars.size,
        hyp_chars: hyp_chars.size,
        deletions: d,
        insertions: i,
        substitutions: s,
        cer: ref_chars.empty? ? nil : (d + i + s).to_f / ref_chars.size,
        long_gap_blocks: blocks.size,
        long_gap_chars: blocks.sum,
        final_delay_ms: (final_delay(rows) if rows && !delay_disabled),
        first_volatile_delay_ms: (first_volatile_delay(rows) if rows && !delay_disabled),
        delay_disabled: delay_disabled,
        speaker_error_rate: speaker_error_rate(pairs),
        speaker_judged_chars: pairs.size
      }
    end

    def self.fmt(v, digits = nil)
      return "-" if v.nil?

      digits && v.is_a?(Float) ? format("%.#{digits}f", v) : v.to_s
    end

    def self.report(r)
      lines = []
      lines << "ref字数 #{r[:ref_chars]}  hyp字数 #{r[:hyp_chars]}"
      lines << "欠け(deletion) #{r[:deletions]}  余分(insertion) #{r[:insertions]}  置換(substitution) #{r[:substitutions]}"
      lines << "CER #{r[:cer].nil? ? '-' : format('%.4f', r[:cer])}"
      lines << "#{LONG_GAP}字以上の連続した欠け 塊#{r[:long_gap_blocks]}  計#{r[:long_gap_chars]}字"
      if (d = r[:final_delay_ms])
        lines << "final到着の遅れms(到着-end) 中央値#{fmt(d[:median], 1)}  p90 #{fmt(d[:p90])}  最大#{fmt(d[:max])}  件数#{d[:count]}"
      end
      if (v = r[:first_volatile_delay_ms])
        lines << "暫定の初回表示の遅れms(到着-start) 中央値#{fmt(v[:median], 1)}  最大#{fmt(v[:max])}  件数#{v[:count]}"
      end
      lines << "遅れは無効（#{r[:delay_disabled]}）" if r[:delay_disabled]
      lines << "話者誤り率 #{fmt(r[:speaker_error_rate], 4)}  (判定した文字#{r[:speaker_judged_chars]})"
      lines.join("\n")
    end

    def self.read_text(path)
      raise Error, "ファイルが無い: #{path}" unless File.file?(path)

      File.read(path, encoding: "UTF-8")
    end

    def self.run(ref_path, hyp_path)
      format = File.extname(hyp_path).downcase == ".tsv" ? :tsv : :txt
      evaluate(read_text(ref_path), read_text(hyp_path), hyp_format: format)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  opts = { json: false }
  usage = "使い方: ruby scripts/measure/score.rb --ref <正解.txt> --hyp <仮説.txt|仮説.tsv> [--json]"
  parser = OptionParser.new do |o|
    o.banner = usage
    o.on("--ref PATH") { |v| opts[:ref] = v }
    o.on("--hyp PATH") { |v| opts[:hyp] = v }
    o.on("--json") { opts[:json] = true }
  end
  begin
    parser.parse!(ARGV)
  rescue OptionParser::ParseError => e
    warn "score.rb: #{e.message}"
    warn usage
    exit 2
  end
  unless opts[:ref] && opts[:hyp]
    warn usage
    exit 2
  end
  begin
    result = Measure::Score.run(opts[:ref], opts[:hyp])
    puts(opts[:json] ? JSON.generate(result) : Measure::Score.report(result))
  rescue Measure::Score::Error => e
    warn "score.rb: #{e.message}"
    exit 1
  end
end
