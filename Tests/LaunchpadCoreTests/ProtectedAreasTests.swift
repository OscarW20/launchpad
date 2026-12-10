import XCTest
@testable import LaunchpadCore

final class ProtectedAreasTests: XCTestCase {
    func testSummaryNamesTheProtectedFoldersAndTheWorktreeRoute() {
        let s = ProtectedAreas.summary
        for name in ["Sources", "Tests", "scripts", ".github", "iOS", "Package.swift", ".git/hooks", "chat history", "worktree"] {
            XCTAssertTrue(s.contains(name), name)
        }
    }

    func testFullAccessDoesNotPromiseEverything() {
        XCTAssertTrue(PermissionLevel.fullAccess.explanation.contains("except the protected areas"))
    }

    /// The list matches what the sandbox really denies.
    func testListMatchesTheSandboxCodeFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = BotSandbox(launchpadRoot: root.path).profile()
        for name in ["Sources", "Tests", "scripts", ".github", "iOS", "Package.swift", ".git/hooks"] {
            XCTAssertTrue(profile.contains("/" + name), name)
            XCTAssertTrue(ProtectedAreas.items[0].contains(name), name)
        }
    }
}
