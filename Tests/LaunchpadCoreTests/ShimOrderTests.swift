import XCTest
@testable import LaunchpadCore

final class ShimOrderTests: XCTestCase {
    func testABrokenShimFolderGoesLastSoARealNodeIsFoundFirst() {
        let dirs = ["/h/.asdf/shims", "/opt/homebrew/bin", "/usr/bin"]
        XCTAssertEqual(CLILocator.demotingBrokenShims(dirs, works: { _ in false }), ["/opt/homebrew/bin", "/usr/bin", "/h/.asdf/shims"])
        XCTAssertEqual(CLILocator.demotingBrokenShims(dirs, works: { _ in true }), dirs, "a working shim keeps its place")
        XCTAssertEqual(CLILocator.demotingBrokenShims(["/a", "/b"], works: { _ in false }), ["/a", "/b"], "only shim folders are judged")
    }

    #if os(macOS)
    /// The real probe: a shim whose node exits non-zero (asdf with no version set) is demoted; one that works stays.
    func testProbeRunsTheShim() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shims-\(UUID().uuidString)")
        let bad = root.appendingPathComponent("bad/shims"), good = root.appendingPathComponent("good/shims")
        for (dir, code) in [(bad, 126), (good, 0)] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let f = dir.appendingPathComponent("node")
            try "#!/bin/sh\necho 'No version is set for command node' >&2\nexit \(code)\n".write(to: f, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let order = CLILocator().orderedForTesting([bad.path, "/opt/homebrew/bin", good.path])
        XCTAssertEqual(order, ["/opt/homebrew/bin", good.path, bad.path])
    }
    #endif
}
