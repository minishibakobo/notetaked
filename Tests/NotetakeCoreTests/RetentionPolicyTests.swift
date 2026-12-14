import Foundation
import Testing
@testable import NotetakeCore

@Test func retentionDefaults() {
    #expect(RetentionPolicy.obsDays == 30)
    #expect(RetentionPolicy.receiptDays == 30)
    #expect(RetentionPolicy.failedInboxDays == 7)
}

@Test func expiredFilesAreOlderThanTheDays() {
    let day: Int64 = 86_400_000
    let now: Int64 = 100 * day
    let files: [(name: String, modifiedMS: Int64)] = [
        ("exact", now - 30 * day),
        ("just-over", now - 30 * day - 1),
        ("fresh", now - day),
    ]
    #expect(RetentionPolicy.expired(files: files, nowMS: now, days: 30) == ["just-over"])
    #expect(RetentionPolicy.expired(files: [], nowMS: now, days: 30).isEmpty)
}

@Test func theCleanupIsDueOncePerDay() {
    let day: Int64 = 86_400_000
    #expect(RetentionPolicy.isDue(lastRunMS: 0, nowMS: day))
    #expect(!RetentionPolicy.isDue(lastRunMS: 1, nowMS: day))
    #expect(!RetentionPolicy.isDue(lastRunMS: 5 * day, nowMS: 5 * day + day - 1))
    // 一度も行っていない（0）なら、いつでも行う
    #expect(RetentionPolicy.isDue(lastRunMS: 0, nowMS: 1_700_000_000_000))
    // 時計が戻って前回より前になっても行わない（従来の「差が1日以上」の判定のまま）
    #expect(!RetentionPolicy.isDue(lastRunMS: 5 * day, nowMS: 4 * day))
}
