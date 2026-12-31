import XCTest
@testable import AltSign
@testable import SideloaderKit

/// Since 2026-12-25 Apple refuses requests that don't name the calling app (-20970, issue #12), and
/// most identities provisioned without a serial number (-29004).
final class ClientAppTests: XCTestCase {
    func testServerIdentityNamesAppAndSerial() {
        for serial in ["0", ""] {
            XCTAssertEqual(ALTAppleAPI.gsaClientAppHeaders(serialNumber: serial),
                           ["X-Apple-Client-App-Name": "Xcode", "X-Apple-I-Client-Bundle-Id": "com.apple.dt.Xcode",
                            "X-Apple-I-SRL-NO": "C02000000000"])
        }
    }

    func testLocalAnisetteClaimsNoSerial() {
        let h = ALTAppleAPI.gsaClientAppHeaders(serialNumber: "REALSERIAL")
        XCTAssertEqual(h["X-Apple-Client-App-Name"], "Xcode")
        XCTAssertNil(h["X-Apple-I-SRL-NO"])
    }

    func testProvisioningRequestMatchesSignIn() {
        let info = Anisette.Remote.ClientInfo(clientInfo: Anisette.iloaderClientInfo, userAgent: "ua", identity: .iloader, stateKey: "k")
        let r = Anisette.Remote(server: "https://example.com")
            .appleRequest(URL(string: "https://gsa.apple.com/")!, info, (mdLu: "LU", deviceID: "ID"))
        for (k, v) in ALTAppleAPI.gsaClientAppHeaders(serialNumber: Anisette.Remote.serialNumber) {
            XCTAssertEqual(r.value(forHTTPHeaderField: k), v, k)
        }
        XCTAssertNotNil(r.value(forHTTPHeaderField: "X-Apple-I-SRL-NO"))
    }

    func testOnlyEnvironmentMismatchRenewsTheIdentity() {
        func e(_ code: Int) -> NSError { NSError(domain: ALTUnderlyingAppleAPIErrorDomain, code: code) }
        XCTAssertTrue(Anisette.isIdentityRefused(e(-29004)))
        for code in [-20970, -20209, -21669, -36607] { XCTAssertFalse(Anisette.isIdentityRefused(e(code)), "\(code)") }
        XCTAssertFalse(Anisette.isIdentityRefused(NSError(domain: "other", code: -29004)))
        XCTAssertTrue(Anisette.shouldRetryWithOtherIdentity(e(-29004), answeredCode: false))
        XCTAssertFalse(Anisette.shouldRetryWithOtherIdentity(e(-20970), answeredCode: false))
    }

    /// Existing users' saved identities are found under these keys.
    func testStateKeysUnchanged() {
        XCTAssertEqual(Anisette.stateKey("https://s", .server), "https://s")
        XCTAssertEqual(Anisette.stateKey("https://s", .thisMac), "https://s thisMac")
        XCTAssertEqual(Anisette.stateKey("https://s", .iloader), "https://s iloader")
    }
}
