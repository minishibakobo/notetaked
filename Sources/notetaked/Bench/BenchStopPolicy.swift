/// 音声の終わりの後に無音を流して結果を待つのを、いつやめるか
struct BenchStopPolicy: Sendable {
    var audioEndMS: Int
    /// 最後の結果からこの間何も届かなければやめる
    var quietMS = 3_000
    /// 音声の終わりからこの間を超えたら、結果が届き続けていてもやめる
    var limitMS = 20_000

    /// 静けさは音声の終わりより前の結果からは数えない。終わり前の結果だけで打ち切ると、
    /// 束で遅れて届く後ろの確定を取り逃がすため
    func shouldStop(elapsedMS: Int, lastResultMS: Int?) -> Bool {
        guard elapsedMS >= audioEndMS else { return false }
        if elapsedMS - audioEndMS >= limitMS { return true }
        let quietFrom = max(lastResultMS ?? audioEndMS, audioEndMS)
        return elapsedMS - quietFrom >= quietMS
    }
}
