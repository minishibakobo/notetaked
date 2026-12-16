#!/usr/bin/env ruby
# frozen_string_literal: true

# 使い方: ruby scripts/measure/cut.rb <収録dir> <source> <開始秒> <長さ秒> <出力.wav>
#
# 収録の生音声(<source>.pcm: 16kHz・float32・mono・ヘッダなし・little endian)から
# 区間を切り、16kHz・16bit PCM・monoのWAVで書く。標準出力には、切った区間の先頭の
# epoch msを1行で出す(timed.jsonlの時刻と突き合わせるため)。

require "json"

module Measure
  module Cut
    class Error < StandardError; end

    RATE = 16_000
    BYTES_PER_FLOAT = 4

    def self.cut(dir, source, start_sec, len_sec, out_path)
      start_sec = Float(start_sec)
      len_sec = Float(len_sec)
      raise Error, "開始秒は0以上: #{start_sec}" if start_sec.negative?
      raise Error, "長さ秒は正: #{len_sec}" unless len_sec.positive?

      pcm_path = File.join(dir, "#{source}.pcm")
      raise Error, "pcmが無い: #{pcm_path}" unless File.file?(pcm_path)

      anchor_ms, anchor_sample = read_anchor(File.join(dir, "#{source}.meta.jsonl"))

      total = File.size(pcm_path) / BYTES_PER_FLOAT
      first = (start_sec * RATE).round
      count = (len_sec * RATE).round
      raise Error, "長さが1サンプルに満たない: #{len_sec}" if count < 1
      raise Error, "開始が範囲外: #{start_sec}秒 (全体#{total / RATE.to_f}秒)" if first >= total

      # 終端をまたぐ最後の半端な区間は、あるぶんだけ書く。抜粋を終端まで取りたい時に
      # 長さを数え直させないため。短くなった時は標準エラーに出して気づけるようにする。
      available = [count, total - first].min
      warn "区間が終端をまたぐ: #{available}/#{count}サンプルだけ書く" if available < count

      floats = File.open(pcm_path, "rb") do |f|
        f.seek(first * BYTES_PER_FLOAT)
        f.read(available * BYTES_PER_FLOAT).unpack("e*")
      end

      File.binwrite(out_path, wav_bytes(floats.map { |x| to_s16(x) }))
      anchor_ms + ((first - anchor_sample) * 1000.0 / RATE).round
    end

    def self.read_anchor(meta_path)
      raise Error, "metaが無い: #{meta_path}" unless File.file?(meta_path)

      # 実データでは1行目がstate(retrying等)で、anchorは後の行にある。最初のanchorを使う。
      anchor = nil
      File.foreach(meta_path) do |line|
        record = JSON.parse(line)
        next unless record.is_a?(Hash) && record["t"] == "anchor"

        anchor = record
        break
      end
      raise Error, "metaにanchorが無い: #{meta_path}" if anchor.nil?
      raise Error, "metaのanchorにmsが無い: #{meta_path}" unless anchor["ms"].is_a?(Numeric)

      [anchor["ms"], anchor["sample"] || 0]
    rescue JSON::ParserError => e
      raise Error, "metaを読めない: #{e.message[0, 60]}"
    end

    # 32767倍の対称な丸め。-1.0が-32768にならないので、符号を反転しても飽和しない。
    def self.to_s16(x)
      return 0 if x.nan?

      (x.clamp(-1.0, 1.0) * 32_767).round
    end

    def self.wav_bytes(samples)
      data = samples.pack("s<*")
      header = ["RIFF", 36 + data.bytesize, "WAVE", "fmt ", 16, 1, 1, RATE, RATE * 2, 2, 16, "data", data.bytesize]
                 .pack("a4Va4a4VvvVVvva4V")
      header + data
    end
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.size != 5
    warn "使い方: ruby scripts/measure/cut.rb <収録dir> <source> <開始秒> <長さ秒> <出力.wav>"
    exit 2
  end
  begin
    puts Measure::Cut.cut(*ARGV)
  rescue Measure::Cut::Error, ArgumentError => e
    warn "cut.rb: #{e.message}"
    exit 1
  end
end
