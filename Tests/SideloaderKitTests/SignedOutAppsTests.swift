// Tests for apps left behind by a signed-out account: they're never retried, they stay listed,
// signing in again brings them back, and "Remove from list" drops only the chosen record.
// Uses temporary files only; no device, network or real SideStep data.

import XCTest
@testable import SideloaderKit

final class SignedOutAppsTests: XCTestCase {
    private var dir = ""
    private var savedTracked = "", savedAccounts = ""

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "sidestep-signedout-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/apps", withIntermediateDirectories: true)
        savedTracked = Tracked.path; savedAccounts = AccountStore.path
        Tracked.path = dir + "/tracked.json"; AccountStore.path = dir + "/accounts.json"
    }
    override func tearDown() {
        Tracked.path = savedTracked; AccountStore.path = savedAccounts
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func app(_ name: String, _ appleID: String, udid: String = "U1", bundle: String? = nil) -> TrackedApp {
        TrackedApp(name: name, origBundleID: "orig.\(name)", source: "", installedBundleID: bundle ?? "inst.\(name)",
                   appleID: appleID, udid: udid, lastInstalled: 0)
    }
    private func signIn(_ ids: String...) {
        AccountStore.write(ids.map { AccountRecord(dsid: "d", authToken: "t", appleID: $0, identifier: "i", firstName: "", lastName: "") })
    }

    func testSignedOutAppsAreKeptButNotRefreshed() {
        signIn("in@example.com")
        Tracked.write([app("A", "in@example.com"), app("B", "out@example.com"), app("Legacy", "")])
        XCTAssertEqual(Tracked.refreshable().map(\.name), ["A", "Legacy"])
        XCTAssertEqual(Tracked.all().count, 3)
    }

    func testSigningInAgainMakesThemRefreshable() {
        signIn("in@example.com")
        Tracked.write([app("B", "out@example.com")])
        XCTAssertTrue(Tracked.refreshable().isEmpty)
        signIn("in@example.com", "out@example.com")
        XCTAssertEqual(Tracked.refreshable().map(\.name), ["B"])
    }

    func testRefreshOneNamesTheSignedOutAccount() async {
        signIn("in@example.com")
        do {
            _ = try await Sideloader.refreshOne(app("B", "out@example.com"), userInitiated: true, log: { _ in })
            XCTFail("should have thrown")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("out@example.com is signed out"), error.localizedDescription)
        }
    }

    func testForgetDropsOneRecordAndKeepsASharedCachedApp() {
        let cached = dir + "/apps/" + Sideloader.sanitize("inst.B") + ".app"
        try? FileManager.default.createDirectory(atPath: cached, withIntermediateDirectories: true)
        let one = app("B", "out@example.com", udid: "U1"), two = app("B", "out@example.com", udid: "U2")
        Tracked.write([app("A", "in@example.com"), one, two])
        Sideloader.forgetApp(one, appsDir: dir + "/apps")
        XCTAssertEqual(Tracked.all().map(\.id), ["inst.A@U1", "inst.B@U2"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: cached), "another device still uses it")
        Sideloader.forgetApp(two, appsDir: dir + "/apps")
        XCTAssertEqual(Tracked.all().map(\.id), ["inst.A@U1"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cached))
    }
}
