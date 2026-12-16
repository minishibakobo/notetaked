// 合成音声を、会議室の残響・離れたマイク・雑音・内蔵マイクの帯域で劣化させる。
// 正解の文が分かる音声を実音声に近づけ、認識の欠けがどの段階で出るかを測る材料にする。
//
//   swift scripts/measure/degrade.swift <in.wav> <out.wav> --rt60 <秒> --distance-db <dB> \
//       --noise <none|babble|fan> --snr <dB> [--seed N] [--laptop]
//   swift scripts/measure/degrade.swift --self-test
//
// 標準のmacOSとAccelerate・AVFoundationだけを使う。`say`は必ず-oでファイルへ出し、音は鳴らさない。
//
// 設計で選んだ値（briefが決めていない所）:
// - 残響の尾のエネルギーは、距離0dBの時に直接音の-6dB（DRR +6dB）。そこから`--distance-db`だけ直接音を下げる。
// - 尾は直接音の2ms後から始める（最初の反射を直接音に重ねない）。
// - 音声の区間のRMSは、20msの枠のRMSが最大枠の10%（-20dB）を超えた枠だけで測る。

import Accelerate
import AVFoundation
import Foundation

let sampleRate = 16000
let tailOnsetSamples = 32
let tailEnergyRelativeToDirect: Float = 0.25

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - 乱数

/// 同じseedで同じ列になる乱数。標準のRandomNumberGeneratorは再現できないため使わない。
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func nextUInt64() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// (0, 1]
    mutating func uniform() -> Double {
        Double(nextUInt64() >> 11 + 1) / Double(1 << 53)
    }

    mutating func gaussianArray(_ count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        var i = 0
        while i < count {
            let radius = (-2 * log(uniform())).squareRoot()
            let angle = 2 * Double.pi * uniform()
            out[i] = Float(radius * cos(angle))
            if i + 1 < count { out[i + 1] = Float(radius * sin(angle)) }
            i += 2
        }
        return out
    }
}

// MARK: - 測る道具

func rms(_ x: [Float]) -> Float {
    guard !x.isEmpty else { return 0 }
    var value: Float = 0
    vDSP_rmsqv(x, 1, &value, vDSP_Length(x.count))
    return value
}

func decibels(_ ratio: Float) -> Float { 20 * log10(max(ratio, 1e-12)) }

/// 声がある枠だけのRMS。無音の区間を含めると、SNRの基準が声より小さくなるため。
func activeRMS(_ x: [Float], frame: Int = 320, relativeThreshold: Float = 0.1) -> Float {
    let frameCount = x.count / frame
    guard frameCount > 0 else { return rms(x) }
    let frameRMS = (0..<frameCount).map { rms(Array(x[($0 * frame)..<(($0 + 1) * frame)])) }
    let threshold = (frameRMS.max() ?? 0) * relativeThreshold
    var sumSquares: Double = 0
    var samples = 0
    for (index, level) in frameRMS.enumerated() where level > threshold {
        for value in x[(index * frame)..<((index + 1) * frame)] { sumSquares += Double(value * value) }
        samples += frame
    }
    return samples == 0 ? rms(x) : Float((sumSquares / Double(samples)).squareRoot())
}

// MARK: - 残響

/// 指数減衰する白色雑音の尾。振幅の減衰は`rt60`秒で-60dB、長さは`rt60`の1.2倍、エネルギーは1に揃える。
func makeTail(rt60: Double, seed: UInt64) -> [Float] {
    let length = Int(rt60 * 1.2 * Double(sampleRate))
    guard length > 0 else { return [] }
    var rng = SeededRandom(seed: seed)
    var tail = rng.gaussianArray(length)
    for i in 0..<length {
        let seconds = Double(i) / Double(sampleRate)
        tail[i] *= Float(pow(10, -3 * seconds / rt60))
    }
    var energy: Float = 0
    vDSP_svesq(tail, 1, &energy, vDSP_Length(length))
    var scale = 1 / energy.squareRoot()
    vDSP_vsmul(tail, 1, &scale, &tail, 1, vDSP_Length(length))
    return tail
}

/// 直接音1本と尾。直接音は`distanceDb`だけ尾より下げる。`rt60`が0なら直接音だけ。
func makeImpulseResponse(rt60: Double, distanceDb: Float, seed: UInt64) -> [Float] {
    let direct = powf(10, -distanceDb / 20)
    guard rt60 > 0 else { return [direct] }
    let tail = makeTail(rt60: rt60, seed: seed)
    var response = [Float](repeating: 0, count: tailOnsetSamples + tail.count)
    response[0] = direct
    let tailGain = tailEnergyRelativeToDirect.squareRoot()
    for i in 0..<tail.count { response[tailOnsetSamples + i] = tail[i] * tailGain }
    return response
}

/// 入力と同じ長さに切る畳み込み。尾の続きは捨てる（正解の時刻を入力と揃えるため）。
func convolve(_ signal: [Float], _ response: [Float]) -> [Float] {
    let taps = response.count
    guard taps > 1 else {
        var gain = response.first ?? 0
        var out = [Float](repeating: 0, count: signal.count)
        vDSP_vsmul(signal, 1, &gain, &out, 1, vDSP_Length(signal.count))
        return out
    }
    let padded = [Float](repeating: 0, count: taps - 1) + signal
    var out = [Float](repeating: 0, count: signal.count)
    response.withUnsafeBufferPointer { filter in
        // 負のstrideは相関でなく畳み込みになる。filterは末尾の要素を指す
        vDSP_conv(padded, 1, filter.baseAddress! + (taps - 1), -1, &out, 1,
                  vDSP_Length(signal.count), vDSP_Length(taps))
    }
    return out
}

// MARK: - 雑音

/// 白色雑音を1次のローパスにした、低域寄りの定常雑音。
func fanNoise(count: Int, seed: UInt64) -> [Float] {
    var rng = SeededRandom(seed: seed)
    let white = rng.gaussianArray(count)
    var out = [Float](repeating: 0, count: count)
    var state: Float = 0
    for i in 0..<count {
        state = 0.95 * state + white[i]
        out[i] = state
    }
    return out
}

/// 無関係な声を同じ大きさで重ね、足りなければ繰り返す。声ごとに開始位置をずらす。
func babbleNoise(count: Int, seed: UInt64, sources: [[Float]]) -> [Float] {
    var rng = SeededRandom(seed: seed)
    var out = [Float](repeating: 0, count: count)
    for source in sources where !source.isEmpty {
        var gain = 1 / max(activeRMS(source), 1e-9)
        var offset = Int(rng.nextUInt64() % UInt64(source.count))
        var scaled = [Float](repeating: 0, count: source.count)
        vDSP_vsmul(source, 1, &gain, &scaled, 1, vDSP_Length(source.count))
        for i in 0..<count {
            out[i] += scaled[offset]
            offset += 1
            if offset == scaled.count { offset = 0 }
        }
    }
    return out
}

/// `signal`の声のRMSに対して`snr`dBになる大きさで`noise`を足す。noiseは入力より短くても繰り返す。
func mix(signal: [Float], noise: [Float], snr: Float) -> [Float] {
    guard !noise.isEmpty, rms(noise) > 0 else { return signal }
    let gain = activeRMS(signal) / rms(noise) / powf(10, snr / 20)
    var out = signal
    for i in 0..<signal.count { out[i] += noise[i % noise.count] * gain }
    return out
}

// MARK: - 帯域

/// 100Hz以下と7kHz以上を落とす。内蔵マイクの帯域を、2次のButterworth（RBJ）2段で近似する。
func laptopBand(_ x: [Float]) -> [Float] {
    func biquad(highpass: Bool, cutoff: Double) -> [Double] {
        let omega = 2 * Double.pi * cutoff / Double(sampleRate)
        let alpha = sin(omega) / (2 * (0.5).squareRoot())
        let c = cos(omega)
        let a0 = 1 + alpha
        let b: [Double] = highpass
            ? [(1 + c) / 2, -(1 + c), (1 + c) / 2]
            : [(1 - c) / 2, 1 - c, (1 - c) / 2]
        return [b[0] / a0, b[1] / a0, b[2] / a0, -2 * c / a0, (1 - alpha) / a0]
    }
    let coefficients = biquad(highpass: true, cutoff: 100) + biquad(highpass: false, cutoff: 7000)
    guard let setup = vDSP_biquad_CreateSetup(coefficients, 2) else { return x }
    defer { vDSP_biquad_DestroySetup(setup) }
    var delay = [Float](repeating: 0, count: 2 * 2 + 2)
    var out = [Float](repeating: 0, count: x.count)
    vDSP_biquad(setup, &delay, x, 1, &out, 1, vDSP_Length(x.count))
    return out
}

// MARK: - 入出力

func clip(_ x: [Float]) -> [Float] { x.map { min(1, max(-1, $0)) } }

func toInt16(_ x: Float) -> Int16 {
    Int16((min(1, max(-1, x)) * 32767).rounded())
}

func readMono16k(_ path: String) throws -> [Float] {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let inputFormat = file.processingFormat
    guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
        throw Failure("読み込みのbufferを確保できない: \(path)")
    }
    try file.read(into: inputBuffer)
    if inputFormat.sampleRate == Double(sampleRate), inputFormat.channelCount == 1 {
        return Array(UnsafeBufferPointer(start: inputBuffer.floatChannelData![0], count: Int(inputBuffer.frameLength)))
    }
    guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate),
                                           channels: 1, interleaved: false),
          let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
        throw Failure("16kHz monoへ変換できない: \(path)")
    }
    let capacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * Double(sampleRate) / inputFormat.sampleRate) + 1024
    guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
        throw Failure("変換のbufferを確保できない: \(path)")
    }
    var supplied = false
    var conversionError: NSError?
    let status = converter.convert(to: outputBuffer, error: &conversionError) { _, inputStatus in
        if supplied {
            inputStatus.pointee = .endOfStream
            return nil
        }
        supplied = true
        inputStatus.pointee = .haveData
        return inputBuffer
    }
    if status == .error { throw Failure("変換に失敗: \(path) \(conversionError?.localizedDescription ?? "")") }
    return Array(UnsafeBufferPointer(start: outputBuffer.floatChannelData![0], count: Int(outputBuffer.frameLength)))
}

/// 16kHz・16bit・monoのWAV。AVAudioFileの書き出しは丸めが読めないため、ヘッダーを自分で書く。
func writeWav16(_ path: String, _ samples: [Float]) throws {
    var data = Data()
    func append<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }
    let bytes = UInt32(samples.count * 2)
    data.append(contentsOf: Array("RIFF".utf8)); append(36 + bytes)
    data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16))
    append(UInt16(1)); append(UInt16(1)); append(UInt32(sampleRate)); append(UInt32(sampleRate * 2))
    append(UInt16(2)); append(UInt16(16))
    data.append(contentsOf: Array("data".utf8)); append(bytes)
    for sample in samples { append(toInt16(sample)) }
    try data.write(to: URL(fileURLWithPath: path))
}

// MARK: - babble

/// 速さと高さを同時に変える（再生速度を変える）簡単な再標本化。声を話者ごとに変える。
func resample(_ x: [Float], speed: Double) -> [Float] {
    guard speed != 1, x.count > 1 else { return x }
    let count = Int(Double(x.count) / speed)
    return (0..<count).map { i in
        let position = Double(i) * speed
        let index = min(Int(position), x.count - 2)
        let fraction = Float(position - Double(index))
        return x[index] * (1 - fraction) + x[index + 1] * fraction
    }
}

func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    if process.terminationStatus != 0 { throw Failure("\(executable)が失敗した(\(process.terminationStatus))") }
}

/// この環境の日本語の声は同じ音声しか出さないため、声の高さ・話速・再標本化で5人を作る。
/// 文は評価の正解（docs/eval/read-aloud/ref.txt）と無関係な自作の台本。
let babbleScript: [(pbas: Int?, rate: Int, speed: Double, text: String)] = [
    (nil, 190, 1.00, "駅前の商店街では、毎週土曜日の朝に小さな市が開かれていて、近所の農家が採れたばかりの野菜や果物を並べています。先月からは、手作りのパンを焼く店も加わり、午前中のうちに売り切れてしまう日もあるそうです。"),
    (25, 170, 0.84, "旅行の計画を立てるときは、まず行きたい場所を紙に書き出して、地図の上で近いものをまとめていきます。移動に時間がかかりすぎないように、一日に回る場所は三つまでにしておくと、ゆっくり景色を楽しめます。"),
    (55, 210, 1.14, "庭の隅に植えたトマトの苗が、梅雨が明けたころから急に背が伸びて、支えの棒をすっかり追い越してしまいました。毎朝、水をやりながら実の色づきを確かめるのが、このところの小さな楽しみになっています。"),
    (35, 185, 0.92, "図書館で借りた小説を読み終えたので、続きの巻を予約しようと思ったのですが、順番待ちの人が多くて、手元に届くのは二か月ほど先になるそうです。待っている間に、積んであった別の本を読み進めることにしました。"),
    (45, 200, 1.06, "新しく引っ越した町には、川沿いに長い散歩道があります。夕方になると、犬を連れた人やジョギングをする人が行き交い、橋の上からは、遠くの山並みが夕日に染まっていく様子がよく見えます。"),
]

func generateBabble(into directory: String) throws {
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    let work = NSTemporaryDirectory() + "degrade-babble-\(ProcessInfo.processInfo.processIdentifier)"
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: work) }
    for (index, entry) in babbleScript.enumerated() {
        let aiff = "\(work)/b\(index).aiff"
        let spoken = (entry.pbas.map { "[[pbas \($0)]]" } ?? "") + entry.text
        try run("/usr/bin/say", ["-v", "Kyoko", "-r", String(entry.rate), "-o", aiff, spoken])
        let samples = resample(try readMono16k(aiff), speed: entry.speed)
        try writeWav16("\(directory)/babble-\(index + 1).wav", samples)
    }
}

func loadBabble(directory: String) throws -> [[Float]] {
    let fileManager = FileManager.default
    func wavs() -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: directory)) ?? []).filter { $0.hasSuffix(".wav") }.sorted()
    }
    if wavs().isEmpty { try generateBabble(into: directory) }
    return try wavs().map { try readMono16k("\(directory)/\($0)") }
}

// MARK: - 劣化の本体

struct Options {
    var input = ""
    var output = ""
    var rt60 = 0.0
    var distanceDb: Float = 0
    var noise = "none"
    var snr: Float = 20
    var seed: UInt64 = 1
    var laptop = false
}

func degrade(_ original: [Float], _ options: Options, babbleDirectory: String) throws -> [Float] {
    var x = original
    if options.rt60 > 0 || options.distanceDb != 0 {
        let response = makeImpulseResponse(rt60: options.rt60, distanceDb: options.distanceDb, seed: options.seed)
        x = convolve(x, response)
        var overall = powf(10, -options.distanceDb / 20)
        vDSP_vsmul(x, 1, &overall, &x, 1, vDSP_Length(x.count))
    }
    switch options.noise {
    case "none": break
    case "fan":
        x = mix(signal: x, noise: fanNoise(count: x.count, seed: options.seed &+ 1), snr: options.snr)
    case "babble":
        let sources = try loadBabble(directory: babbleDirectory)
        x = mix(signal: x, noise: babbleNoise(count: x.count, seed: options.seed &+ 1, sources: sources), snr: options.snr)
    default:
        throw Failure("--noiseはnone|babble|fanのどれか")
    }
    if options.laptop { x = laptopBand(x) }
    return clip(x)
}

func parseOptions(_ arguments: [String]) throws -> Options {
    var options = Options()
    var positional: [String] = []
    var index = 0
    func value() throws -> String {
        index += 1
        guard index < arguments.count else { throw Failure("\(arguments[index - 1])に値が無い") }
        return arguments[index]
    }
    func number<T: LosslessStringConvertible>(_ flag: String) throws -> T {
        guard let parsed = T(try value()) else { throw Failure("\(flag)の値が数でない") }
        return parsed
    }
    while index < arguments.count {
        switch arguments[index] {
        case "--rt60": options.rt60 = try number("--rt60")
        case "--distance-db": options.distanceDb = try number("--distance-db")
        case "--noise": options.noise = try value()
        case "--snr": options.snr = try number("--snr")
        case "--seed": options.seed = try number("--seed")
        case "--laptop": options.laptop = true
        default:
            guard !arguments[index].hasPrefix("--") else { throw Failure("知らない引数: \(arguments[index])") }
            positional.append(arguments[index])
        }
        index += 1
    }
    guard positional.count == 2 else {
        throw Failure("使い方: degrade.swift <in.wav> <out.wav> --rt60 <秒> --distance-db <dB> --noise <none|babble|fan> --snr <dB> [--seed N] [--laptop]")
    }
    options.input = positional[0]
    options.output = positional[1]
    return options
}

// MARK: - self-test

func selfTest() -> Int32 {
    var failures = 0
    func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        print("\(condition ? "ok  " : "FAIL") \(name)\(condition ? "" : " " + detail())")
        if !condition { failures += 1 }
    }

    // 残響: 尾のSchroeder減衰曲線が、RT60の時点で-60dBに届く
    for rt60 in [0.3, 0.6, 0.9] {
        let tail = makeTail(rt60: rt60, seed: 7)
        var remaining = [Double](repeating: 0, count: tail.count + 1)
        for i in stride(from: tail.count - 1, through: 0, by: -1) { remaining[i] = remaining[i + 1] + Double(tail[i] * tail[i]) }
        let atRT60 = 10 * log10(remaining[Int(rt60 * Double(sampleRate))] / remaining[0])
        check("RIRの減衰がRT60 \(rt60)秒で-60dB", abs(atRT60 + 60) < 2, "実測\(atRT60)dB")
        check("RIRの長さがRT60の1.2倍 \(rt60)", tail.count == Int(rt60 * 1.2 * Double(sampleRate)))
    }
    check("同じseedで同じRIR", makeTail(rt60: 0.3, seed: 5) == makeTail(rt60: 0.3, seed: 5))
    check("違うseedで違うRIR", makeTail(rt60: 0.3, seed: 5) != makeTail(rt60: 0.3, seed: 6))
    let nearResponse = makeImpulseResponse(rt60: 0.6, distanceDb: 14, seed: 1)
    check("距離で直接音だけが下がる", abs(nearResponse[0] - powf(10, -14 / 20)) < 1e-6)
    check("rt60 0は直接音だけ", makeImpulseResponse(rt60: 0, distanceDb: 0, seed: 1) == [1])

    // 畳み込み: 素朴な計算と一致し、入力と同じ長さ
    var rng = SeededRandom(seed: 3)
    let signal = rng.gaussianArray(500)
    let response = rng.gaussianArray(40)
    let fast = convolve(signal, response)
    var maxDifference: Float = 0
    for n in 0..<signal.count {
        var expected: Float = 0
        for k in 0..<response.count where n - k >= 0 { expected += signal[n - k] * response[k] }
        maxDifference = max(maxDifference, abs(expected - fast[n]))
    }
    check("畳み込みが素朴な計算と一致", fast.count == signal.count && maxDifference < 1e-3, "最大差\(maxDifference)")

    // 雑音: 声の無い区間があっても、声の区間のRMSに対して狙いのSNR
    var voice = [Float](repeating: 0, count: 32000)
    for i in 8000..<24000 { voice[i] = 0.2 * sinf(Float(i) * 0.3) }
    for target: Float in [25, 10, 5] {
        for kind in ["fan", "babble"] {
            let noise = kind == "fan"
                ? fanNoise(count: 20000, seed: 9)
                : babbleNoise(count: 20000, seed: 9, sources: [rng.gaussianArray(9000), rng.gaussianArray(7000)])
            let mixed = mix(signal: voice, noise: noise, snr: target)
            let added = zip(mixed, voice).map { $0 - $1 }
            let measured = decibels(activeRMS(voice) / rms(added))
            check("SNR \(target)dB（\(kind)）を±0.5dBで混ぜる", abs(measured - target) < 0.5, "実測\(measured)dB")
        }
    }
    check("fanは低域寄り", {
        let noise = fanNoise(count: 20000, seed: 2)
        let difference = zip(noise.dropFirst(), noise).map { $0 - $1 }
        return rms(difference) / rms(noise) < 0.5
    }())

    // 帯域: 100Hz以下と7kHz以上が落ち、会話の帯域は通る
    func toneGain(_ hertz: Float) -> Float {
        let tone = (0..<16000).map { sinf(2 * Float.pi * hertz * Float($0) / Float(sampleRate)) }
        let filtered = laptopBand(tone)
        return decibels(rms(Array(filtered[4000...])) / rms(Array(tone[4000...])))
    }
    check("内蔵マイクの帯域: 50Hzが落ちる", toneGain(50) < -9, "\(toneGain(50))dB")
    check("内蔵マイクの帯域: 1kHzは通る", abs(toneGain(1000)) < 1, "\(toneGain(1000))dB")
    check("内蔵マイクの帯域: 7.8kHzが落ちる", toneGain(7800) < -6, "\(toneGain(7800))dB")

    // クリップとWAV
    check("±1でクリップ", clip([2, -3, 0.5, 1, -1]) == [1, -1, 0.5, 1, -1])
    check("16bitへの丸めが飽和する", toInt16(2) == 32767 && toInt16(-2) == -32767 && toInt16(0.5) == 16384 && toInt16(0) == 0)
    let path = NSTemporaryDirectory() + "degrade-selftest-\(ProcessInfo.processInfo.processIdentifier).wav"
    defer { try? FileManager.default.removeItem(atPath: path) }
    let written: [Float] = [0, 0.5, -0.5, 1, -1, 0.25]
    do {
        try writeWav16(path, written)
        let read = try readMono16k(path)
        check("WAVを書いて読み戻せる（16kHz・16bit・mono）",
              read.count == written.count && zip(read, written).allSatisfy { abs($0 - $1) < 1.0 / 32767 })
    } catch {
        check("WAVを書いて読み戻せる", false, "\(error)")
    }

    // 全体: 劣化が出力を±1に収め、入力と同じ長さにする
    var options = Options()
    options.rt60 = 0.6
    options.distanceDb = 6
    options.noise = "fan"
    options.snr = 15
    options.laptop = true
    let loud = (0..<16000).map { 3 * sinf(Float($0) * 0.1) }
    if let result = try? degrade(loud, options, babbleDirectory: "") {
        check("劣化の出力が±1に収まり入力と同じ長さ", result.count == loud.count && result.allSatisfy { abs($0) <= 1 })
    } else {
        check("劣化の出力が±1に収まり入力と同じ長さ", false)
    }

    print(failures == 0 ? "self-test: 全件ok" : "self-test: \(failures)件失敗")
    return failures == 0 ? 0 : 1
}

// MARK: - main

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--self-test"] { exit(selfTest()) }
do {
    let options = try parseOptions(arguments)
    let babbleDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("babble").path
    let result = try degrade(try readMono16k(options.input), options, babbleDirectory: babbleDirectory)
    try writeWav16(options.output, result)
} catch {
    FileHandle.standardError.write(Data("degrade: \(error)\n".utf8))
    exit(1)
}
