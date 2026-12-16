import Foundation
import Testing
@testable import NotetakeCore

private func seg(
    id: UUID = UUID(),
    device: String,
    owner: String = "小芝",
    source: Source = .mic,
    platform: Platform = .mac,
    start: Int64,
    end: Int64,
    text: String,
    confidence: Double? = nil,
    offset: Int64 = 0,
    global: String? = nil,
    input: InputDevice = .test,
    direction: Direction? = nil,
    levelDBFS: Double? = nil
) -> Record {
    .segment(Segment(
        id: id,
        session: "s1",
        seq: 0,
        device: device,
        deviceName: device,
        owner: owner,
        platform: platform,
        source: source,
        input: input,
        start: start,
        end: end,
        text: text,
        confidence: confidence,
        levelDBFS: levelDBFS,
        speaker: global.map { SpeakerTag(global: $0) },
        direction: direction,
        clockOffsetMS: offset,
        receivedAt: nil
    ))
}

@Test func singleSegmentBecomesUtterance() {
    let id = UUID()
    var r = Reconciler()
    let result = r.apply(seg(id: id, device: "mac1", owner: "小芝", start: 0, end: 1000, text: "こんにちは"))
    #expect(result.count == 1)
    #expect(result[0].speaker == "小芝")
    #expect(result[0].sources == [id])
    #expect(result[0].id == id)
}

@Test func sameDeviceNeverMerges() {
    var r = Reconciler()
    r.apply(seg(device: "mac1", start: 0, end: 3000, text: "こんにちは"))
    r.apply(seg(device: "mac1", start: 0, end: 3000, text: "こんにちは"))
    #expect(r.utterances.count == 2)
}

@Test func segmentsOfDifferentDevicesAtTheSameTimeStaySeparateUtterances() {
    var r = Reconciler()
    let macID = UUID()
    let iphoneID = UUID()
    let first = r.apply(seg(id: macID, device: "mac1", start: 0, end: 3000, text: "明日の会議は十時からです", confidence: 0.8))
    let second = r.apply(seg(id: iphoneID, device: "iphone1", start: 200, end: 3100, text: "明日の会議は10時からです", confidence: 0.9))
    #expect(first.map(\.id) == [macID])
    #expect(second.map(\.id) == [iphoneID])
    #expect(r.utterances.count == 2)
    #expect(r.utterances.map(\.text) == ["明日の会議は十時からです", "明日の会議は10時からです"])
    #expect(r.utterances.allSatisfy { $0.sources.count == 1 && $0.devices.count == 1 })
}

@Test func sessionRecordWrittenWithPeerFieldsStillFolds() throws {
    let line = #"{"t":"session","id":"p-watch","started":5,"owner":"山田","origin":"peer","peer_device":"watch1","peer_session":"123"}"#
    let record = try JSONDecoder().decode(Record.self, from: Data(line.utf8))
    guard case .session(let session) = record else { Issue.record("not a session record"); return }
    #expect(session.peerDevice == "watch1")
    #expect(session.peerSession == "123")

    let utterances = Reconciler.fold([
        record,
        seg(device: "watch1", source: .watch, platform: .watchos, start: 0, end: 1000, text: "こんにちは"),
    ])
    #expect(utterances.count == 1)
}

@Test func clockOffsetApplied() {
    var r = Reconciler()
    let result = r.apply(seg(device: "mac1", start: 1000, end: 2000, text: "こんにちは", offset: -1000))
    #expect(result[0].start == 0)
    #expect(r.utterances[0].start == 0)
}

@Test func speakerNameRenamesLabel() {
    var r = Reconciler()
    let resultA = r.apply(seg(device: "mac1", start: 0, end: 1000, text: "こんにちは", global: "話者1"))
    #expect(resultA[0].speaker == "話者1")

    let renameResult = r.apply(.speakerName(SpeakerNameRecord(speaker: "話者1", name: "田中")))
    #expect(renameResult.count == 1)
    #expect(renameResult[0].speaker == "田中")

    let resultB = r.apply(seg(device: "mac2", start: 5000, end: 6000, text: "さようなら", global: "話者1"))
    #expect(resultB[0].speaker == "田中")
}

@Test func duplicateIdIgnored() {
    var r = Reconciler()
    let record = seg(device: "mac1", start: 0, end: 1000, text: "こんにちは")
    r.apply(record)
    let second = r.apply(record)
    #expect(second == [])
    #expect(r.utterances.count == 1)
}

@Test func emptyTextIgnored() {
    var r = Reconciler()
    let result = r.apply(seg(device: "mac1", start: 0, end: 1000, text: "  "))
    #expect(result == [])
}

@Test func insertKeepsStartOrder() {
    var r = Reconciler()
    r.apply(seg(device: "mac1", start: 5000, end: 6000, text: "明日の会議は十時からです"))
    r.apply(seg(device: "iphone1", start: 1000, end: 2000, text: "資料を送っておきますね"))
    #expect(r.utterances[0].start == 1000)
}

@Test func foldEqualsSequentialApply() {
    let macID = UUID()
    let records: [Record] = [
        seg(id: macID, device: "mac1", source: .mic, start: 0, end: 3000, text: "明日の会議は十時からです", confidence: 0.7, global: "話者1"),
        .speakerName(SpeakerNameRecord(speaker: "話者1", name: "田中")),
        seg(device: "iphone1", source: .mic, start: 200, end: 3100, text: "明日の会議は10時からです", confidence: 0.95),
        seg(device: "watch1", source: .watch, start: 5000, end: 6000, text: "資料を送っておきますね"),
    ]

    let folded = Reconciler.fold(records)

    var manual = Reconciler()
    for record in records {
        manual.apply(record)
    }

    #expect(folded == manual.utterances)
}

@Test func utteranceCarriesInputPlatformAndDirectionOfSegment() {
    var r = Reconciler()
    let d = Direction(azimuthDeg: 90, confidence: 0.9)
    let out = r.apply(seg(device: "ip", platform: .ios, start: 0, end: 1000, text: "こんにちは",
                          input: InputDevice(name: "iPhone マイク", uid: "m", spatial: true), direction: d))
    #expect(out[0].input == "iPhone マイク")
    #expect(out[0].platform == .ios)
    #expect(out[0].direction == d)
}

@Test func speakerlessSegmentShowsTheOwnerEvenAfterASpeakerOnTheSameDevice() {
    var r = Reconciler()
    r.apply(seg(device: "mac1", owner: "山田", start: 0, end: 1000, text: "うん", global: "g2"))
    let out = r.apply(seg(device: "mac1", owner: "山田", start: 1500, end: 2500, text: "連絡きたの"))
    #expect(out[0].speakerID == nil)
    #expect(out[0].speaker == "山田")
}

@Test func restoreFoldsRecordsAndFindsTheLastSeqOfTheDevice() {
    func segment(device: String, seq: Int, start: Int64, text: String) -> Record {
        .segment(
            Segment(
                id: UUID(), session: "s1", seq: seq, device: device, deviceName: device, owner: "山田",
                platform: .mac, source: .mic, input: .test, start: start, end: start + 1000, text: text))
    }

    let restored = Reconciler.restore(
        from: [
            segment(device: "mac1", seq: 7, start: 0, text: "こんにちは"),
            segment(device: "iphone1", seq: 40, start: 5000, text: "資料を送っておきますね"),
        ],
        device: "mac1")

    #expect(restored.lastSeq == 7)
    #expect(restored.reconciler.utterances.count == 2)
}

// MARK: - revision

private func revision(
    _ id: UUID, _ layer: Layer, _ text: String, basis: String? = nil, kept: String? = nil, keptDetail: String? = nil
) -> Record {
    .revision(RevisionRecord(segment: id, layer: layer, text: text, basis: basis, kept: kept, keptDetail: keptDetail))
}

@Test func revisionReplacesUtteranceTextAndLayer() {
    let id = UUID()
    var r = Reconciler()
    r.apply(seg(id: id, device: "mac1", start: 0, end: 1000, text: "きょうわはれ"))
    let changed = r.apply(revision(id, .L2, "今日は晴れ", basis: "mixed"))
    #expect(changed.count == 1)
    #expect(r.utterances[0].text == "今日は晴れ")
    #expect(r.utterances[0].layer == .L2)
    #expect(r.utterances[0].l1Text == "きょうわはれ")
}

@Test func liveSegmentIsL1WithoutRevision() {
    var r = Reconciler()
    r.apply(seg(device: "mac1", start: 0, end: 1000, text: "こんにちは"))
    #expect(r.utterances[0].layer == .L1)
    #expect(r.utterances[0].l1Text == nil)
}

@Test func revisionOfUnknownSegmentIsIgnored() {
    var r = Reconciler()
    r.apply(seg(device: "mac1", start: 0, end: 1000, text: "こんにちは"))
    let changed = r.apply(revision(UUID(), .L2, "別の文"))
    #expect(changed.isEmpty)
    #expect(r.utterances[0].text == "こんにちは")
}

@Test func laterRevisionWinsOverEarlier() {
    let id = UUID()
    var r = Reconciler()
    r.apply(seg(id: id, device: "mac1", start: 0, end: 1000, text: "ろーまじ"))
    r.apply(revision(id, .L2, "L2の文"))
    r.apply(revision(id, .L3, "L3の文"))
    #expect(r.utterances[0].text == "L3の文")
    #expect(r.utterances[0].layer == .L3)
    #expect(r.utterances[0].l1Text == "ろーまじ")
}

@Test func keptRevisionWithoutTextLeavesTheSentenceAndAKeptRevisionNeverReplacesIt() throws {
    let id = UUID()
    var r = Reconciler()
    r.apply(seg(id: id, device: "mac1", start: 0, end: 1000, text: "元の文"))
    r.apply(.revision(RevisionRecord(segment: id, layer: .L3, text: nil, kept: "rejected")))
    #expect(r.utterances[0].text == "元の文")
    #expect(r.utterances[0].l1Text == nil)
    r.apply(.revision(RevisionRecord(segment: id, layer: .L3, text: "別の文", kept: "rejected", keptDetail: "live")))
    #expect(r.utterances[0].text == "元の文")
    let line = try NDJSON.encode(Record.revision(RevisionRecord(segment: id, layer: .L3, text: nil, kept: "rejected")))
    #expect(!line.contains("\"text\""))
}

@Test func keptRevisionWithSameTextLeavesNoMark() {
    let id = UUID()
    var r = Reconciler()
    r.apply(seg(id: id, device: "mac1", start: 0, end: 1000, text: "そのまま"))
    r.apply(revision(id, .L2, "そのまま", kept: "rejected"))
    #expect(r.utterances[0].text == "そのまま")
    #expect(r.utterances[0].layer == .L2)
    #expect(r.utterances[0].l1Text == nil)
}

@Test func revisionBackToL1TextClearsMark() {
    let id = UUID()
    var r = Reconciler()
    r.apply(seg(id: id, device: "mac1", start: 0, end: 1000, text: "元の文"))
    r.apply(revision(id, .L2, "直した文"))
    r.apply(revision(id, .L3, "元の文"))
    #expect(r.utterances[0].l1Text == nil)
}

@Test func emptyOrL1RevisionIsIgnored() {
    let id = UUID()
    var r = Reconciler()
    r.apply(seg(id: id, device: "mac1", start: 0, end: 1000, text: "元の文"))
    #expect(r.apply(revision(id, .L2, "  ")).isEmpty)
    #expect(r.apply(revision(id, .L1, "別")).isEmpty)
    #expect(r.utterances[0].text == "元の文")
}

@Test func foldAppliesRevisionOfProvisionalSegment() {
    let id = UUID()
    let records = [seg(id: id, device: "mac1", start: 0, end: 1000, text: "ろーまじ"), revision(id, .L2, "直した")]
    #expect(Reconciler.fold(records).map(\.text) == ["直した"])
}

@Test func revisionRecordRoundTripsThroughJSON() throws {
    let id = UUID()
    let record = revision(id, .L2, "文", basis: "speech")
    let line = try NDJSON.encode(record)
    #expect(line.contains("\"t\":\"revision\""))
    #expect(line.contains("\"layer\":\"L2\""))
    #expect(try NDJSON.decode(line) == record)
    let kept = revision(id, .L2, "文", kept: "failed", keptDetail: "timeout")
    let keptLine = try NDJSON.encode(kept)
    #expect(keptLine.contains("\"kept\":\"failed\""))
    #expect(keptLine.contains("\"kept_detail\":\"timeout\""))
    #expect(try NDJSON.decode(keptLine) == kept)
}

@Test func revisionOfProvisionalSegmentVanishesOnceTheFinalizedRunIsImported() {
    let provisionalID = UUID()
    let finalID = UUID()
    let provisional = seg(id: provisionalID, device: "mac1", start: 0, end: 1000, text: "暫定")
    let l2 = revision(provisionalID, .L2, "暫定の合成")
    #expect(Reconciler.fold([provisional, l2]).map(\.text) == ["暫定の合成"])

    let finalSegment = Record.segment(
        Segment(
            id: finalID, session: "s1", seq: 1, device: "mac1", deviceName: "mac1", owner: "小芝", platform: .mac,
            source: .mic, input: .test, start: 0, end: 1000, text: "確定", pass: .final, run: 1))
    let finalized = Record.finalized(FinalizedRecord(run: 1, device: "mac1", sources: [.mic]))
    let folded = Reconciler.fold([provisional, l2, finalSegment, finalized])
    #expect(folded.map(\.text) == ["確定"])
    #expect(folded.map(\.id) == [finalID])
}

@Test func legacySegmentWithoutLayerDecodesAsL1() throws {
    let id = UUID()
    let modern = try NDJSON.encode(seg(id: id, device: "mac1", start: 0, end: 1000, text: "旧"))
    let legacy = modern.replacingOccurrences(of: ",\"layer\":\"L1\"", with: "")
    #expect(!legacy.contains("layer"))
    guard case .segment(let decoded) = try NDJSON.decode(legacy) else {
        Issue.record("segではない")
        return
    }
    #expect(decoded.layer == .L1)
    #expect(decoded.text == "旧")
}

// MARK: - LiveUtterances

private func utterance(_ id: UUID, start: Int64, text: String) -> Utterance {
    var r = Reconciler()
    r.apply(seg(id: id, device: "mac1", start: start, end: start + 1000, text: text))
    return r.utterances[0]
}

@Test func liveUpsertOverwritesSameIdAndAppendsNew() {
    let a = UUID(), b = UUID()
    var list: [Utterance] = []
    LiveUtterances.upsert(utterance(a, start: 0, text: "L1"), into: &list)
    LiveUtterances.upsert(utterance(b, start: 5000, text: "次"), into: &list)
    LiveUtterances.upsert(utterance(a, start: 0, text: "L2"), into: &list)
    #expect(list.map(\.text) == ["L2", "次"])
    #expect(list.count == 2)
}

@Test func liveUpsertKeepsStartOrderAndArrivalOrderOnTies() {
    let a = UUID(), b = UUID(), c = UUID()
    var list: [Utterance] = []
    LiveUtterances.upsert(utterance(a, start: 3000, text: "後"), into: &list)
    LiveUtterances.upsert(utterance(b, start: 1000, text: "先1"), into: &list)
    LiveUtterances.upsert(utterance(c, start: 1000, text: "先2"), into: &list)
    #expect(list.map(\.text) == ["先1", "先2", "後"])
}

// ライブ表示の、収録をまたぐ再送の扱い

private func prefixedUtterance(_ prefix: String?, id: UUID = UUID(), text: String = "文") -> Utterance {
    var utterance = Utterance(
        id: id, start: 0, end: 1, speakerID: nil, speaker: "私", text: text, confidence: nil, source: .mic,
        platform: .mac, ownerLabel: "私", input: "mic", sources: [id], devices: ["mac"], direction: nil,
        locationInput: "mic", locationPlatform: .mac, locationSource: .mic, locationDirection: nil,
        locationLevelDBFS: nil)
    utterance.prefix = prefix
    return utterance
}

@Test func liveDisplayIgnoresAUtteranceFromAnotherRecording() {
    #expect(!LiveUtterances.accepts(prefixedUtterance("old"), displayedPrefix: "new"))
}

@Test func liveDisplayAcceptsAUtteranceFromTheDisplayedRecording() {
    #expect(LiveUtterances.accepts(prefixedUtterance("new"), displayedPrefix: "new"))
}

@Test func liveDisplayKeepsTheOldBehaviourWhenEitherPrefixIsMissing() {
    #expect(LiveUtterances.accepts(prefixedUtterance(nil), displayedPrefix: "new"))
    #expect(LiveUtterances.accepts(prefixedUtterance("old"), displayedPrefix: nil))
}

@Test func utteranceMadeFromASegmentCarriesItsRecordingPrefixThroughJSON() throws {
    var reconciler = Reconciler()
    let segment = Segment(
        id: UUID(), session: "2026-12-11_100000", seq: 1, device: "mac", deviceName: "Mac", owner: "私",
        platform: .mac, source: .mic, input: .test, start: 1_000, end: 2_000, text: "今日は晴れ")
    let utterance = try #require(reconciler.apply(.segment(segment)).first)
    #expect(utterance.prefix == "2026-12-11_100000")
    let decoded = try JSONDecoder().decode(Utterance.self, from: JSONEncoder().encode(utterance))
    #expect(decoded.prefix == "2026-12-11_100000")
}

@Test func utteranceWithoutAPrefixKeyStillDecodes() throws {
    var reconciler = Reconciler()
    let segment = Segment(
        id: UUID(), session: "p", seq: 1, device: "mac", deviceName: "Mac", owner: "私",
        platform: .mac, source: .mic, input: .test, start: 1_000, end: 2_000, text: "今日は晴れ")
    let utterance = try #require(reconciler.apply(.segment(segment)).first)
    var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(utterance)) as? [String: Any])
    object["prefix"] = nil
    let decoded = try JSONDecoder().decode(Utterance.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(decoded.prefix == nil)
}

// ライブ表示の状態（LiveDisplay）。閉じた収録の後片付けが裏で続いても、表示へ混ざらない

@Test func liveDisplayOverwritesTheShownUtteranceOfTheDisplayedRecordingEvenAfterItStopped() {
    let id = UUID()
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    #expect(display.apply(prefixedUtterance("p1", id: id, text: "L1")).outcome == .added)

    // 停止の後も、表示が直前の収録のままなら、遅れて届いたL2は上書きする
    #expect(display.apply(prefixedUtterance("p1", id: id, text: "L2")).outcome == .replaced)
    #expect(display.utterances.map(\.text) == ["L2"])
}

@Test func liveDisplayDropsALateResendOfAClosedRecordingOnceANewRecordingIsShown() {
    let old = UUID()
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.apply(prefixedUtterance("p1", id: old, text: "L1"))
    display.begin(prefix: "p2")
    display.setVolatile("暫定", source: .mic, prefix: "p2")

    #expect(display.apply(prefixedUtterance("p1", id: old, text: "L2")).outcome == .rejected)
    display.setVolatile("古い暫定", source: .mic, prefix: "p1")

    #expect(display.utterances.isEmpty)
    #expect(display.volatile[.mic] == "暫定")
}

@Test func liveDisplayKeepsTheVolatileTextWhenAnExistingUtteranceIsReplacedButClearsItForANewOne() {
    let first = UUID()
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.apply(prefixedUtterance("p1", id: first, text: "L1"))
    display.setVolatile("次の暫定", source: .mic, prefix: "p1")

    #expect(display.apply(prefixedUtterance("p1", id: first, text: "L2")).outcome == .replaced)
    #expect(display.volatile[.mic] == "次の暫定")
    #expect(display.apply(prefixedUtterance("p1", text: "次")).outcome == .added)
    #expect(display.volatile[.mic] == nil)
}
