#if !targetEnvironment(macCatalyst)
import XCTest
@testable import NasFinder

final class AiShotRecoveryTests: XCTestCase {
    func testFailedPrivateCutCanOnlyRetryWithinItsScope() async throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: scratch) }
        let root = scratch.appendingPathComponent("pending", isDirectory: true)
        let raw = scratch.appendingPathComponent("synthetic.mov")
        try Data("incomplete QA recording".utf8).write(to: raw)
        let waiting = try AiShotPendingTrim.retain(recording: raw, trigger: 3, timing: .normal, kind: .impact, isPrivate: true, root: root)
        XCTAssertFalse(files.fileExists(atPath: raw.path))
        XCTAssertTrue(AiShotPendingTrim.list(isPrivate: false, root: root).isEmpty)
        XCTAssertEqual(AiShotPendingTrim.list(isPrivate: true, root: root).map(\.id), [waiting.id])
        do {
            _ = try await waiting.retry(root: root)
            XCTFail("A damaged recording must never become a project clip.")
        } catch {}
        let directory = root.appendingPathComponent(waiting.id.uuidString)
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: directory.path)), ["trim.json", "recording.mov"])
        XCTAssertTrue(try XCTUnwrap(root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup))
        try waiting.discard(root: root)
        XCTAssertTrue(AiShotPendingTrim.list(isPrivate: true, root: root).isEmpty)
    }
}
#endif
