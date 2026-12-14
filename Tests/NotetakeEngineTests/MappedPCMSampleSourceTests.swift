import Foundation
import NotetakeCore
import XCTest

@testable import NotetakeEngine

final class MappedPCMSampleSourceTests: XCTestCase {
    private func writePCM(_ samples: [Float], extraBytes: [UInt8] = []) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mapped-\(UUID().uuidString).pcm")
        try (CapturePCM.encode(samples) + Data(extraBytes)).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testCountsWholeSamplesOnly() throws {
        let url = try writePCM([0.5, -1, 0.25], extraBytes: [1, 2])
        XCTAssertEqual(try MappedPCMSampleSource(url: url).sampleCount, 3)
    }

    func testCopiesFromAnOffsetAndStopsAtTheEnd() throws {
        let source = try MappedPCMSampleSource(url: try writePCM([0.5, -1, 0.25, 2]))

        var buffer = [Float](repeating: 9, count: 6)
        try buffer.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 1, count: 6)
        }
        XCTAssertEqual(buffer, [-1, 0.25, 2, 9, 9, 9])

        var untouched = [Float](repeating: 9, count: 2)
        try untouched.withUnsafeMutableBufferPointer {
            try source.copySamples(into: $0.baseAddress!, offset: 4, count: 2)
        }
        XCTAssertEqual(untouched, [9, 9])
    }

    func testReturnsSamplesInARangeClampedToTheFile() throws {
        let source = try MappedPCMSampleSource(url: try writePCM([0.5, -1, 0.25, 2]))
        XCTAssertEqual(source.samples(in: 1..<3), [-1, 0.25])
        XCTAssertEqual(source.samples(in: 2..<10), [0.25, 2])
        XCTAssertTrue(source.samples(in: 5..<8).isEmpty)
    }
}
