import Foundation
import Testing
@testable import NotetakeCore

@Test func theTailIsTheLastNonEmptyLine() {
    #expect(StderrTail.lastLine(of: "a\nb\n\n") == "b")
    #expect(StderrTail.lastLine(of: "only") == "only")
}

@Test func anEmptyOutputHasNoTail() {
    #expect(StderrTail.lastLine(of: "") == "")
    #expect(StderrTail.lastLine(of: "\n\n") == "")
}

@Test func theTailOfBytesDecodesUTF8AndTreatsUndecodableBytesAsEmpty() {
    #expect(StderrTail.lastLine(of: Data("エラー\n理由".utf8)) == "理由")
    #expect(StderrTail.lastLine(of: Data([0xFF, 0xFE])) == "")
}
