// SideloaderKit — shared provisioning + signing + install pipeline for SideStep.
// Handles: local Anisette, session persistence, keychain password (for unattended
// refresh), AltStore-format source parsing + IPA download, the provision→sign→
// install flow for any app, tracking installed apps, and a 7-day refresh.
import Foundation
import AltSign
import SwiftBridge
import CryptoKit
import Security

public enum SideErr: LocalizedError {
    case fail(String)
    /// A step ran past its deadline and was abandoned, so the caller can give up
    /// cleanly and retry on the next beacon/timer instead of hanging forever.
    case timeout(String)
    /// The device couldn't be registered because this Apple ID hit Apple's per-type
    /// device-registration limit. Carries the account it failed on, the device's name,
    /// and the other Apple IDs already in SideStep (so the UI can offer a retry).
    case deviceLimit(appleID: String, deviceName: String, bundleID: String, others: [String])
    public var errorDescription: String? {
        switch self {
        case .fail(let s): return s
        case .timeout(let s): return s
        case .deviceLimit(let aid, let dev, _, _):
            return "Apple won’t register \(dev.isEmpty ? "this device" : "“\(dev)”") on \(aid) — it has reached Apple’s limit on how many devices this Apple ID can register. Install with a different Apple ID to add more devices."
        }
    }
}

public func cont<T>(_ body: (@escaping (T?, Error?) -> Void) -> Void) async throws -> T {
    try await withCheckedThrowingContinuation { c in
        body { value, error in
            if let value { c.resume(returning: value) }
            else { c.resume(throwing: error ?? SideErr.fail("nil result")) }
        }
    }
}

let SideStepSupportDir = NSString(string: "~/Library/Application Support/SideStep").expandingTildeInPath

// Anisette (Apple sign-in headers): see Anisette.swift.

// MARK: - Account persistence (multiple Apple IDs; each free ID = 3 app slots)

/// One Apple developer team the account belongs to. type: 3=free, 1/2=paid.
public struct TeamInfo: Codable, Identifiable, Sendable, Hashable {
    public var id: String       // ALTTeam.identifier
    public var name: String
    public var type: Int
    public init(id: String, name: String, type: Int) { self.id = id; self.name = name; self.type = type }
    public var isPaid: Bool { type == 1 || type == 2 }
    public var label: String { "\(name) — \(isPaid ? "1 year" : "7 days")" }
}

public struct AccountRecord: Codable, Identifiable, Sendable {
    public var dsid, authToken, appleID, identifier, firstName, lastName: String
    public var teamType: Int = -1      // chosen team's ALTTeamType raw: 3=free, 1/2=paid
    public var teamName: String = ""   // chosen team's name
    public var teamID: String = ""     // chosen team's identifier (durable selection key)
    public var teams: [TeamInfo] = []  // every team this Apple ID belongs to
    public var id: String { appleID }
    public var teamChosen: Bool { !teamID.isEmpty }
    public var needsTeamChoice: Bool { teams.count > 1 && teamID.isEmpty }
    public var displayName: String {
        let n = "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? appleID : "\(n) (\(appleID))"
    }
    public var isPaid: Bool { teamType == 1 || teamType == 2 }
    public var validity: String {
        switch teamType {
        case 3: return "Free · apps expire after 7 days"
        case 1, 2: return "Paid · apps last 1 year"
        default: return ""
        }
    }
}

extension AccountRecord {
    // Lenient decode so records written before teamType/teamName still load.
    enum CodingKeys: String, CodingKey { case dsid, authToken, appleID, identifier, firstName, lastName, teamType, teamName, teamID, teams }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dsid = try c.decode(String.self, forKey: .dsid)
        authToken = try c.decode(String.self, forKey: .authToken)
        appleID = try c.decode(String.self, forKey: .appleID)
        identifier = try c.decode(String.self, forKey: .identifier)
        firstName = try c.decode(String.self, forKey: .firstName)
        lastName = try c.decode(String.self, forKey: .lastName)
        teamType = try c.decodeIfPresent(Int.self, forKey: .teamType) ?? -1
        teamName = try c.decodeIfPresent(String.self, forKey: .teamName) ?? ""
        teamID = try c.decodeIfPresent(String.self, forKey: .teamID) ?? ""
        teams = try c.decodeIfPresent([TeamInfo].self, forKey: .teams) ?? []
    }
}

public enum AccountStore {
    nonisolated(unsafe) static var path = SideStepSupportDir + "/accounts.json"   // var: tests use a temporary file
    public static func records() -> [AccountRecord] {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let list = try? JSONDecoder().decode([AccountRecord].self, from: d) else { return [] }
        return list
    }
    static func write(_ list: [AccountRecord]) {
        try? FileManager.default.createDirectory(atPath: SideStepSupportDir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(list) { try? d.write(to: URL(fileURLWithPath: path)) }
    }
    public static func add(account: ALTAccount, session: ALTAppleAPISession) {
        let old = records().first { $0.appleID == account.appleID }
        var list = records().filter { $0.appleID != account.appleID }
        var rec = AccountRecord(dsid: session.dsid, authToken: session.authToken, appleID: account.appleID,
                                identifier: account.identifier, firstName: account.firstName, lastName: account.lastName)
        // Signing in again (e.g. "Sign In Again" after a session expired) must keep the team the
        // user chose. Dropping it made resolveTeam fall back to the FREE team, so a paid-team user
        // silently got free-team signing (3-app limit, 7-day expiry). setTeams re-checks the
        // choice against the fresh team list right after.
        if let old {
            rec.teams = old.teams; rec.teamID = old.teamID; rec.teamType = old.teamType; rec.teamName = old.teamName
        }
        list.append(rec)
        write(list)
        ReauthGate.clear(account.appleID)   // a fresh session ends any pause on automatic sign-in
    }
    public static func remove(_ appleID: String) {
        write(records().filter { $0.appleID != appleID })
        Keychain.clear(appleID)
        CertStore.clear(appleID)
        ReauthGate.clear(appleID)
    }
    /// Record every team an Apple ID belongs to. Keeps an existing valid choice; auto-picks
    /// when there's exactly one team; leaves the choice empty (so the UI prompts) when there
    /// are several and none has been chosen yet.
    public static func setTeams(_ appleID: String, _ teams: [TeamInfo]) {
        var list = records()
        guard let i = list.firstIndex(where: { $0.appleID == appleID }) else { return }
        list[i].teams = teams
        if let sel = teams.first(where: { $0.id == list[i].teamID }) {
            list[i].teamType = sel.type; list[i].teamName = sel.name          // refresh label
        } else if teams.count == 1, let only = teams.first {
            list[i].teamID = only.id; list[i].teamType = only.type; list[i].teamName = only.name
        } else {
            list[i].teamID = ""; list[i].teamType = -1; list[i].teamName = ""  // ambiguous → prompt
        }
        write(list)
    }
    /// Explicit user choice of which team to sign with.
    public static func chooseTeam(_ appleID: String, id: String) {
        var list = records()
        guard let i = list.firstIndex(where: { $0.appleID == appleID }),
              let t = list[i].teams.first(where: { $0.id == id }) else { return }
        list[i].teamID = t.id; list[i].teamType = t.type; list[i].teamName = t.name
        write(list)
    }
    /// The team identifier the user picked for this Apple ID, if any.
    public static func chosenTeamID(for appleID: String) -> String? {
        let id = records().first(where: { $0.appleID == appleID })?.teamID ?? ""
        return id.isEmpty ? nil : id
    }
    /// Reconstruct (account, session) with a FRESH anisette (durable creds are dsid+authToken).
    public static func session(for appleID: String) -> (ALTAccount, ALTAppleAPISession)? {
        guard let r = records().first(where: { $0.appleID == appleID }), let anisette = Anisette.fresh() else { return nil }
        let account = ALTAccount()
        account.appleID = r.appleID; account.identifier = r.identifier
        account.firstName = r.firstName; account.lastName = r.lastName
        return (account, ALTAppleAPISession(dsid: r.dsid, authToken: r.authToken, anisetteData: anisette))
    }
    /// Why `session(for:)` just returned nil — for logs and the UI.
    public static func sessionFailureReason(for appleID: String) -> String {
        if !records().contains(where: { $0.appleID == appleID }) { return "no saved account for \(appleID)" }
        return Anisette.lastFailure ?? "couldn’t get Apple’s sign-in data (anisette)"
    }
    public static var appleIDs: [String] { records().map(\.appleID) }
}

// MARK: - Keychain (Apple-ID password, so the refresh daemon can re-auth unattended)

public enum Keychain {
    private static let service = "com.decent.sidestep.appleid"
    public static func savePassword(_ password: String, for appleID: String) {
        let acct = appleID.data(using: .utf8)!, pw = password.data(using: .utf8)!
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: appleID]
        SecItemDelete(base as CFDictionary)
        var add = base; add[kSecValueData as String] = pw; _ = acct
        SecItemAdd(add as CFDictionary, nil)
    }
    public static func password(for appleID: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: appleID,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    public static func clear(_ appleID: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service,
                       kSecAttrAccount as String: appleID] as CFDictionary)
    }
}

// MARK: - Certificate persistence (reuse ONE cert per account so re-signing one app
// doesn't invalidate the account's other apps — a free ID has only one cert)

public enum CertStore {
    static func path(_ appleID: String) -> String { SideStepSupportDir + "/cert-\(Sideloader.sanitize(appleID)).json" }
    public static func save(_ cert: ALTCertificate, for appleID: String) {
        guard let data = cert.data, let key = cert.privateKey else { return }
        let obj: [String: String] = ["serial": cert.serialNumber, "data": data.base64EncodedString(), "key": key.base64EncodedString()]
        try? FileManager.default.createDirectory(atPath: SideStepSupportDir, withIntermediateDirectories: true)
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        let p = path(appleID)
        try? d.write(to: URL(fileURLWithPath: p))
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
    }
    public static func load(for appleID: String) -> ALTCertificate? {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path(appleID))),
              let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: String],
              let ds = obj["data"], let ks = obj["key"],
              let data = Data(base64Encoded: ds), let key = Data(base64Encoded: ks),
              let cert = ALTCertificate(data: data) else { return nil }
        cert.privateKey = key
        return cert
    }
    public static func clear(_ appleID: String) { try? FileManager.default.removeItem(atPath: path(appleID)) }
}

// MARK: - AltStore-format source + tracked apps

public struct SourceApp: Decodable, Identifiable, Sendable {
    public var name: String
    public var bundleIdentifier: String
    public var downloadURL: String
    public var version: String?
    public var localizedDescription: String?
    public var iconURL: String?
    public var developerName: String?
    public var sourceName: String = ""      // which source it came from (set by the catalog)
    public var sourceWebsite: String = ""   // the source's own website (fallback "more info")
    public var id: String { bundleIdentifier }

    /// A "more info" page for this app: the GitHub project behind a github.com /
    /// raw.githubusercontent.com download URL, else the source's own website. nil only
    /// when neither exists, so the UI links whenever a URL is available.
    public var infoURL: URL? {
        // 1) the GitHub project behind a github download URL
        if let d = URL(string: downloadURL), let host = d.host,
           host == "github.com" || host == "raw.githubusercontent.com" {
            let parts = d.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if parts.count >= 2 { return URL(string: "https://github.com/\(parts[0])/\(parts[1])") }
        }
        // 2) fall back to the source's own website (for non-GitHub downloads)
        if !sourceWebsite.isEmpty, let u = URL(string: sourceWebsite),
           let s = u.scheme, s == "http" || s == "https" { return u }
        return nil
    }

    enum CodingKeys: String, CodingKey { case name, bundleIdentifier, downloadURL, version, versions, localizedDescription, iconURL, developerName }
    struct Ver: Decodable { var downloadURL: String?; var version: String? }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        bundleIdentifier = (try? c.decode(String.self, forKey: .bundleIdentifier)) ?? ""
        localizedDescription = try? c.decode(String.self, forKey: .localizedDescription)
        iconURL = try? c.decode(String.self, forKey: .iconURL)
        developerName = try? c.decode(String.self, forKey: .developerName)
        // v1 has top-level downloadURL/version; v2 nests them under versions[0].
        let versions = (try? c.decode([Ver].self, forKey: .versions)) ?? []
        downloadURL = (try? c.decode(String.self, forKey: .downloadURL)) ?? versions.first?.downloadURL ?? ""
        version = (try? c.decode(String.self, forKey: .version)) ?? versions.first?.version
    }
    // Manual init so the catalog can stamp sourceName.
    public init(name: String, bundleIdentifier: String, downloadURL: String, version: String?,
                localizedDescription: String?, iconURL: String?, developerName: String?, sourceName: String) {
        self.name = name; self.bundleIdentifier = bundleIdentifier; self.downloadURL = downloadURL
        self.version = version; self.localizedDescription = localizedDescription; self.iconURL = iconURL
        self.developerName = developerName; self.sourceName = sourceName
    }
}
struct AltSource: Decodable { var name: String?; var website: String?; var apps: [SourceApp] }

public struct TrackedApp: Codable, Identifiable {
    public var name: String
    public var origBundleID: String
    public var source: String          // cached .app path (or https/local before caching)
    public var installedBundleID: String
    public var appleID: String = ""    // which account signed it
    public var udid: String = ""       // which device it was installed to
    public var deviceName: String = ""
    public var validityDays: Int = 7   // 7 (free) or 365 (paid)
    public var appIDIdentifier: String = ""   // Apple App-ID id, for deletion
    public var lastInstalled: Double?
    public var version: String = ""           // the app's CFBundleShortVersionString
    public var githubRepo: String = ""        // "owner/name" if installed from GitHub Releases
    public var githubTag: String = ""         // the release tag of the currently-installed build
    public var origin: String = ""            // how it was found: an http source URL, or the .ipa path
    public var id: String { installedBundleID + "@" + udid }

    /// True when SideStep will fetch NEW versions for this app (GitHub repo or an
    /// AltStore/http source). A plain local .ipa is a one-time install (re-signed to
    /// stay alive, but the content never changes).
    public var autoUpdates: Bool { !githubRepo.isEmpty || origin.hasPrefix("http") }
    /// Human-readable "how this app was found", for the UI + the on-device overlay.
    public var foundVia: String {
        if !githubRepo.isEmpty { return "GitHub — \(githubRepo)" }
        if origin.hasPrefix("http") { return "AltStore — \(origin)" }
        if !origin.isEmpty { return "File — \((origin as NSString).lastPathComponent)" }
        return "File"
    }
    /// Seconds until the provisioning profile expires (negative = expired).
    public var secondsUntilExpiry: Double? {
        guard let li = lastInstalled else { return nil }
        return (li + Double(validityDays) * 86400) - Date().timeIntervalSince1970
    }
}

extension TrackedApp {
    // Lenient decode so entries written before the newer fields still load.
    enum CodingKeys: String, CodingKey { case name, origBundleID, source, installedBundleID, appleID, udid, deviceName, validityDays, appIDIdentifier, lastInstalled, version, githubRepo, githubTag, origin }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        origBundleID = try c.decode(String.self, forKey: .origBundleID)
        source = try c.decode(String.self, forKey: .source)
        installedBundleID = try c.decode(String.self, forKey: .installedBundleID)
        appleID = try c.decodeIfPresent(String.self, forKey: .appleID) ?? ""
        udid = try c.decodeIfPresent(String.self, forKey: .udid) ?? ""
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        validityDays = try c.decodeIfPresent(Int.self, forKey: .validityDays) ?? 7
        appIDIdentifier = try c.decodeIfPresent(String.self, forKey: .appIDIdentifier) ?? ""
        lastInstalled = try c.decodeIfPresent(Double.self, forKey: .lastInstalled)
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? ""
        githubRepo = try c.decodeIfPresent(String.self, forKey: .githubRepo) ?? ""
        githubTag = try c.decodeIfPresent(String.self, forKey: .githubTag) ?? ""
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? ""
    }
}

public enum Tracked {
    nonisolated(unsafe) static var path = SideStepSupportDir + "/tracked.json"   // var: tests use a temporary file
    /// Serialises read-modify-write of tracked.json: installs to different devices now run in
    /// parallel, and two unlocked upserts would each drop the other's record.
    private static let lock = NSRecursiveLock()
    public static func all() -> [TrackedApp] {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let list = try? JSONDecoder().decode([TrackedApp].self, from: d) else { return [] }
        return list
    }
    static func write(_ list: [TrackedApp]) {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.createDirectory(atPath: SideStepSupportDir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(list) { try? d.write(to: URL(fileURLWithPath: path)) }
    }
    public static func upsert(_ app: TrackedApp) {
        lock.lock(); defer { lock.unlock() }
        var list = all().filter { !($0.installedBundleID == app.installedBundleID && $0.udid == app.udid) }
        list.append(app)
        write(list)
    }
    public static func remove(installedBundleID: String, udid: String) {
        lock.lock(); defer { lock.unlock() }
        write(all().filter { !($0.installedBundleID == installedBundleID && $0.udid == udid) })
    }

    // MARK: apps left behind by a signed-out account

    /// True when the Apple ID that signed this app is no longer signed in, so nothing can re-sign
    /// it. Signing out keeps the app's record: signing in again makes it refresh normally. Records
    /// from before accounts were recorded (empty appleID) use the first account, so never count.
    public static func isSignedOut(_ t: TrackedApp, signedIn: Set<String>) -> Bool {
        !t.appleID.isEmpty && !signedIn.contains(t.appleID)
    }
    public static func isSignedOut(_ t: TrackedApp) -> Bool {
        isSignedOut(t, signedIn: Set(AccountStore.appleIDs))
    }
    /// The apps worth trying to refresh or update. Every automatic path uses this, not all():
    /// an app whose account is signed out can only fail ("Couldn't sign in to … automatically").
    public static func refreshable() -> [TrackedApp] {
        let ids = Set(AccountStore.appleIDs)
        return all().filter { !isSignedOut($0, signedIn: ids) }
    }
    public static func signedOutReason(_ t: TrackedApp) -> String {
        "\(t.appleID) is signed out of SideStep. Sign in to it again, or remove \(t.name) under “Signed-out accounts”."
    }
}

/// Remembers app builds that a specific device can NEVER run (e.g. an iPad-only app on an
/// iPhone → installd's `DeviceFamilyNotSupported`). Without this the beacon cascade and the
/// RefreshDaemon re-download, re-sign and re-fail the same build on every pass — which pinned
/// the "busy" lock (so the user's own "Update app now" got "Still updating — hang on…") and
/// burned Apple's re-sign / device-registration quota. Keyed by (udid|bundle) → the failing
/// build's key; a NEW build (different tag/version → different key) is retried automatically.
enum IncompatibleStore {
    static let path = SideStepSupportDir + "/incompatible.json"
    private static func load() -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))) ?? [:]
    }
    private static func save(_ d: [String: String]) {
        try? FileManager.default.createDirectory(atPath: SideStepSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(d) { try? data.write(to: URL(fileURLWithPath: path)) }
    }
    private static func k(_ udid: String, _ bundle: String) -> String { "\(udid)|\(bundle)" }
    static func isKnownBad(udid: String, bundle: String, buildKey: String) -> Bool {
        load()[k(udid, bundle)] == buildKey
    }
    static func markBad(udid: String, bundle: String, buildKey: String) {
        var d = load(); d[k(udid, bundle)] = buildKey; save(d)
    }
}

/// The latest AVAILABLE version of an app (its newest GitHub release / catalog build), kept
/// independently of any device. This is the "version cache": refreshing it only talks to the
/// source, so the UI can show what an auto-updating app WILL be and a manual refresh works with
/// no device connected. Per-device *installed* versions still live on each TrackedApp; this is the
/// target they converge to. Keyed by the app's original bundle id (shared across teams/devices).
public enum LatestVersionStore {
    static let path = SideStepSupportDir + "/latest.json"
    private static func load() -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: URL(fileURLWithPath: path)))) ?? [:]
    }
    private static func save(_ d: [String: String]) {
        try? FileManager.default.createDirectory(atPath: SideStepSupportDir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(d) { try? data.write(to: URL(fileURLWithPath: path)) }
    }
    public static func version(forOrigBundle b: String) -> String? {
        let v = load()[b]; return (v?.isEmpty == false) ? v : nil
    }
    public static func set(_ v: String, forOrigBundle b: String) {
        guard !v.isEmpty else { return }
        var d = load(); d[b] = v; save(d)
    }
}

// MARK: - Download progress

/// Session delegate for `Sideloader.downloadFile`: reports byte progress (throttled to
/// ~10/sec) as the download runs, moves the finished file into place, and resumes the
/// caller's continuation exactly once. Owns nothing beyond the transfer; the session is
/// invalidated on completion so it doesn't leak.
final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let dest: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private var cont: CheckedContinuation<Void, Error>?
    private var lastReport = Date.distantPast
    private var moveError: Error?

    init(dest: URL, onProgress: @escaping @Sendable (Int64, Int64) -> Void,
         cont: CheckedContinuation<Void, Error>) {
        self.dest = dest; self.onProgress = onProgress; self.cont = cont
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = Date()
        let done = totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
        guard done || now.timeIntervalSince(lastReport) >= 0.1 else { return }
        lastReport = now
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    // The temp file is deleted the moment this returns, so move it synchronously here.
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            moveError = SideErr.fail("download failed (HTTP \(http.statusCode))"); return
        }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
        } catch { moveError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let c = cont; cont = nil
        session.finishTasksAndInvalidate()
        if let error = error { c?.resume(throwing: error) }
        else if let moveError { c?.resume(throwing: moveError) }
        else { c?.resume() }
    }
}

// MARK: - Provision + sign + install

/// Bounds a blocking subprocess. A `Process` read/`waitUntilExit()` can hang forever
/// if the device stops responding mid-install (the classic wedged-update case) — and
/// async cancellation can't interrupt that blocking call. This watchdog SIGTERMs (then
/// SIGKILLs after a short grace) the process once it outlives its deadline, which
/// unblocks the read so the caller can throw and retry later instead of hanging.
/// Cancel it as soon as the process exits on its own.
/// Shared URLSessions with real deadlines. `URLSession.shared` has effectively no
/// overall timeout, so a connection that stalls mid-transfer (dead Wi-Fi, a server
/// that accepts the socket but never responds) leaves the awaiting task suspended
/// forever. That matters here because the beacon updater's `withTimeout` can't truly
/// abandon an in-flight URLSession `await` (a throwing task group awaits its children,
/// and a bare URLSession await ignores cancellation) — so an un-timed-out request is
/// exactly what pins the `busy` flag and locks the updater out. Every network call in
/// SideloaderKit routes through one of these bounded sessions instead.
public enum Net {
    /// Small JSON/metadata calls (GitHub API, AltStore catalogs, source manifests).
    public static let api: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 30    // no progress for 30s → fail
        c.timeoutIntervalForResource = 60   // hard cap on the whole request
        c.waitsForConnectivity = false      // offline → fail fast, don't park the task
        return URLSession(configuration: c)
    }()
    /// Config for large file downloads (IPA/app archives) — longer, but still bounded
    /// below the 360s beacon-update deadline so the session gives up first (a clean
    /// throw + retry) rather than relying on the busy self-heal backstop.
    public static func downloadConfiguration() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 60    // 60s with no bytes received → give up
        c.timeoutIntervalForResource = 300  // whole download must finish within 5 min
        c.waitsForConnectivity = false
        return c
    }
}

final class ProcessWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private var _fired = false
    var fired: Bool { lock.lock(); defer { lock.unlock() }; return _fired }
    init(_ p: Process, seconds: TimeInterval) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) { [weak p] in
            self.lock.lock()
            if self.done { self.lock.unlock(); return }
            self._fired = true
            self.lock.unlock()
            guard let p, p.isRunning else { return }
            p.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
    }
    func cancel() { lock.lock(); done = true; lock.unlock() }
}

/// One-shot gate: runs the FIRST `run` body and drops every later one. Used to resume a
/// racing continuation exactly once (resuming a CheckedContinuation twice traps), so whichever
/// of `withTimeout`'s two racers gets there first wins and the loser is silently ignored.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        body()
    }
}

/// Keyed async mutexes (FIFO per key) for device installs and Apple-ID work.
///
/// `devices` (key = UDID): every install path — the beacon updater (refreshOne), the
/// RefreshDaemon sweep (refreshAll), manual installs, and the beacon cascade — funnels through
/// `Sideloader.install()`, which holds its device's gate for the whole install. Two installs to
/// the SAME device must never overlap: iOS aborts one with "IXSimpleInstaller canceling existing
/// coordinator (Coordinator superseded)", seen on the phone as an endless "Still updating — hang
/// on…" then a failure. Different devices DON'T conflict, so they install in parallel. (Until
/// 0.2.74 this was one process-wide gate, which also queued unrelated devices behind each other.)
///
/// `accounts` (key = lowercased Apple ID): the Apple-API phase of an install (session check /
/// re-login, team, device registration, certificate, App IDs, profiles, the shared per-team
/// signed-app cache, signing). Two parallel installs on one Apple ID could otherwise both see
/// "no usable certificate" and each create one — revoking the other's — or both run a re-login.
/// Lock order is always devices → accounts, so the two can't deadlock.
actor KeyedGate {
    private var held: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    func acquire(_ key: String) async {
        if !held.contains(key) { held.insert(key); return }
        await withCheckedContinuation { waiters[key, default: []].append($0) }
    }
    func release(_ key: String) {
        if var w = waiters[key], !w.isEmpty {
            let next = w.removeFirst()
            waiters[key] = w.isEmpty ? nil : w
            next.resume()   // hand the gate straight to the next waiter for this key
        } else {
            held.remove(key)
        }
    }
    func isHeld(_ key: String) -> Bool { held.contains(key) }
}

public enum InstallGate {
    static let devices = KeyedGate()
    static let accounts = KeyedGate()
    static func accountKey(_ appleID: String) -> String { appleID.lowercased() }
    /// True while some install already holds this device (a new one would queue behind it).
    public static func deviceBusy(_ udid: String) async -> Bool { await devices.isHeld(udid) }
}

public struct Sideloader {
    /// The device IP a beacon came from, scoped to that beacon's install task (and the child /
    /// unstructured Tasks it spawns, e.g. inside withTimeout). Replaces the old process-wide
    /// `setenv("IWISH_IP")`, which parallel beacon installs would overwrite for each other.
    /// install() falls back to the IWISH_IP env var (Provision CLI) and then DeviceIPCache.
    @TaskLocal public static var beaconIP: String?
    static func hintIP() -> String? {
        if let ip = beaconIP, !ip.isEmpty { return ip }
        return ProcessInfo.processInfo.environment["IWISH_IP"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Run an async step under a hard deadline. If `op` doesn't finish in time we throw
    /// `SideErr.timeout`, so a stuck Apple-API/network call can't wedge the beacon updater —
    /// the device just retries on its next beacon. (Blocking subprocess steps are additionally
    /// bounded by ProcessWatchdog, since cancellation alone can't interrupt them.)
    ///
    /// DELIBERATELY UNSTRUCTURED. The obvious implementation — a `withThrowingTaskGroup` that
    /// races `op` against a sleeper — does NOT work here: a structured group awaits *all* its
    /// children before returning, so when `op` parks in an uncancellable `await` (a hung
    /// ALTAppleAPI continuation, or a bare URLSession await that ignores cancellation) the group
    /// never drains and this function never returns. That is exactly what pinned the beacon
    /// `busy` latch until the process was restarted. Instead we race two detached Tasks through a
    /// single continuation: the instant either finishes we resume and return, and we simply
    /// ABANDON the loser. A genuinely wedged `op` keeps running orphaned, but it no longer blocks
    /// the updater — `busy` is released and the next beacon is serviced.
    static func withTimeout<T: Sendable>(_ seconds: TimeInterval, _ label: String,
                                         _ op: @escaping @Sendable () async throws -> T) async throws -> T {
        let once = Once()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            let work = Task {
                do { let v = try await op(); once.run { cont.resume(returning: v) } }
                catch { once.run { cont.resume(throwing: error) } }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                once.run {
                    work.cancel()   // best-effort; an uncancellable await ignores it — hence "abandon"
                    cont.resume(throwing: SideErr.timeout("\(label) timed out after \(Int(seconds))s — will retry later."))
                }
            }
        }
    }

    /// True when an Apple provisioning error means the account hit its device-registration
    /// cap (free IDs: a handful of devices). Misclassifying this as a generic failure once
    /// showed users "integrity could not be verified" instead of the real cause. Pure so
    /// the regression suite can pin it.
    public static func isDeviceLimitError(_ text: String) -> Bool {
        let t = text.lowercased()
        return t.contains("maximum number of registered") || t.contains("5405")
    }

    /// Friendly pair-over-USB guidance for a Wi-Fi/direct-IP install failure that's really a
    /// missing trust/pair record (err -21 / -8), or nil if it's some other failure. Replaces
    /// the cryptic "lockdown handshake err -21" users used to see.
    public static func wifiPairingHint(_ ipOut: String) -> String? {
        let lc = ipOut.lowercased()
        guard lc.contains("pair record") || lc.contains("handshake by ip")
            || lc.contains("err -21") || lc.contains("err -8") else { return nil }
        return "Couldn’t open a trusted Wi-Fi session with this device. Two things enable wireless installs: (1) plug it in once via USB, unlock, and tap “Trust This Computer”; and (2) in Finder, click the device → General → tick “Show this iPhone/iPad when on Wi-Fi” → Apply. Then keep the device unlocked and try again. (Until then, a USB cable always works.)"
    }

    /// Pull the helper's actual ">>> …FAILED: <reason>" line (installd's real error text)
    /// out of its output, rather than a blind tail slice that would cut off the front of a
    /// long message (e.g. "APIInternalError: Failed to set app extension placeholders…").
    /// Public + pure so the regression suite can pin this parsing.
    public static func installFailReason(_ out: String) -> String {
        if let line = out.split(separator: "\n").last(where: { $0.contains("FAILED") }) {
            return line.replacingOccurrences(of: ">>> ", with: "")
                       .replacingOccurrences(of: "DIRECT-IP INSTALL FAILED: ", with: "")
                       .replacingOccurrences(of: "INSTALL FAILED: ", with: "")
                       .trimmingCharacters(in: .whitespaces)
        }
        return String(out.suffix(300))
    }

    /// Whether an install failure is worth retrying. Transient device-side AFC/lockdown
    /// hiccups — most visibly ">>> INSTALL FAILED: afc write" partway through a large IPA,
    /// seen on back-to-back installs before the device's AFC service has settled — clear on
    /// a fresh session, so a retry lands. Signing/verification failures ("ApplicationVerification
    /// Failed", "app extension placeholders", a bad/unreadable IPA) are deterministic: retrying
    /// just re-uploads the IPA for nothing, so we fail fast on those. Pure so the regression
    /// suite can pin the classification.
    public static func isRetryableInstallFailure(_ reason: String) -> Bool {
        let r = reason.lowercased()
        return r.contains("afc write") || r.contains("afc open")
            || r.contains("afc client") || r.contains("could not start afc")
            || r.contains("lockdown handshake")
    }

    @discardableResult
    public static func run(_ tool: String, _ args: [String], cwd: URL? = nil, env: [String: String]? = nil,
                    timeout: TimeInterval = 180, okStatuses: Set<Int32> = [0]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        if let env { var e = ProcessInfo.processInfo.environment; env.forEach { e[$0] = $1 }; p.environment = e }
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        // Release the pipe's two FDs as soon as we return, independent of when ARC deallocs the
        // Pipe (the Process retains it, and on a long-lived dispatch block the pool may not drain
        // for a long time). Without this, run() — called every RefreshDaemon tick — bleeds FDs
        // until the process hits EMFILE and every install/refresh fails. See RefreshDaemon.start.
        defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        try p.run()
        let watchdog = ProcessWatchdog(p, seconds: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        watchdog.cancel()
        if watchdog.fired && p.terminationReason == .uncaughtSignal {
            throw SideErr.timeout("\((tool as NSString).lastPathComponent) timed out after \(Int(timeout))s — will retry later.")
        }
        let out = String(data: data, encoding: .utf8) ?? ""
        // A non-zero exit used to be SILENTLY IGNORED — a subprocess-level false-OK. When
        // `unzip` hit a truncated download, or `zip` ran out of disk mid-archive, run()
        // returned "success" and the corrupt archive went to the device, where installd
        // reported the cryptic "PackageExtractionFailed: Could not extract archive". Treat
        // a disallowed exit status as a hard, legible error instead.
        // NOTE: `unzip` returns 1 for BENIGN warnings (e.g. extra bytes in an .ipa) on a
        // perfectly good archive — extract/list callers pass okStatuses:[0,1] so only >=2
        // (genuine corruption) is fatal.
        if p.terminationReason == .exit && !okStatuses.contains(p.terminationStatus) {
            let tail = out.split(separator: "\n").suffix(6).joined(separator: " | ")
            throw SideErr.fail("\((tool as NSString).lastPathComponent) failed (exit \(p.terminationStatus))\(tail.isEmpty ? "" : ": \(tail)")")
        }
        return out
    }

    /// Fail LOUDLY on the Mac if `path` is not a readable zip archive, BEFORE it is ever
    /// handed to the device. A truncated download or a re-zip that ran out of disk leaves an
    /// archive whose central directory can't be read (`unzip -l` exits >=2); catching that
    /// here turns installd's opaque "PackageExtractionFailed: Could not extract archive"
    /// into a clear, actionable cause. (This is the false-OK class the regression suite
    /// guards — never trust an unverified "it worked".)
    public static func verifyArchive(_ path: String) throws {
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int) ?? 0
        guard let fh = FileHandle(forReadingAtPath: path) else { throw SideErr.fail("archive missing: \(path)") }
        let magic = fh.readData(ofLength: 2); try? fh.close()
        guard magic == Data([0x50, 0x4b]) else {   // "PK" — a real zip; an HTML error page / partial file is not
            throw SideErr.fail("not a valid .ipa (\(size) bytes, missing PK header) — the download or packaging step failed")
        }
        _ = try run("/usr/bin/unzip", ["-l", path], okStatuses: [0, 1])   // reads the central directory; throws on >=2
    }

    /// Like run(), but delivers each output line to `onLine` as it arrives (so
    /// progress can be forwarded live). Returns the full combined output.
    static func runStreaming(_ tool: String, _ args: [String], cwd: URL? = nil,
                             timeout: TimeInterval = 300, onLine: (String) -> Void) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        let h = pipe.fileHandleForReading
        // Same FD-leak guard as run() — close both ends on return so a wedged/long-lived caller
        // can't strand the subprocess's pipe FDs and march the process toward EMFILE.
        defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        try p.run()
        let watchdog = ProcessWatchdog(p, seconds: timeout)
        var full = "", buf = ""
        while case let d = h.availableData, !d.isEmpty {
            let s = String(decoding: d, as: UTF8.self); full += s; buf += s
            while let nl = buf.firstIndex(of: "\n") {
                let line = String(buf[..<nl]); buf.removeSubrange(...nl)
                if !line.isEmpty { onLine(line) }
            }
        }
        if !buf.isEmpty { onLine(buf) }
        p.waitUntilExit()
        watchdog.cancel()
        if watchdog.fired && p.terminationReason == .uncaughtSignal {
            throw SideErr.timeout("\((tool as NSString).lastPathComponent) timed out after \(Int(timeout))s — will retry later.")
        }
        return full
    }

    static func plistValue(_ key: String, _ plistPath: String) -> String? {
        (try? run("/usr/libexec/PlistBuddy", ["-c", "Print :\(key)", plistPath]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func sanitize(_ s: String) -> String {
        let r = s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        return r.isEmpty ? "app" : r
    }
    /// Directory holding the bundled device helpers. Resolution order:
    ///  1. $SIDESTEP_HELPER_DIR (explicit override — the regression harness pins this so a
    ///     headless CLI can't fall back to a stale copy),
    ///  2. the app bundle's Contents/Helpers/idevice,
    ///  3. the repo's Helpers/idevice (dev fallback).
    /// NOTE: this used to fall back to ~/altstore-fork/imd/dist which went STALE (a July-28
    /// pre-fix helper), so the Provision CLI silently ran the old false-OK installer.
    static func helperDir() -> String {
        if let d = ProcessInfo.processInfo.environment["SIDESTEP_HELPER_DIR"], !d.isEmpty { return d }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/idevice").path
        if FileManager.default.isExecutableFile(atPath: bundled + "/idevicehelper") { return bundled }
        return NSString(string: "~/altstore-fork/AltSign-SS/Helpers/idevice").expandingTildeInPath
    }
    /// The bundled libimobiledevice helper (device list/install/uninstall). No Python needed.
    static func helperPath() -> String { helperDir() + "/idevicehelper" }

    // MARK: - Developer Mode (iOS 16+)

    public enum DevMode { case enabled, disabled, unsupported, unknown }

    /// Where to point the user when Developer Mode is off.
    public static let developerModeHelp =
        "On the device, open Settings ▸ Privacy & Security ▸ scroll to the bottom ▸ Developer Mode ▸ turn it On. " +
        "The device restarts; after it reboots, unlock it and tap “Turn On” to confirm. (Requires iOS/iPadOS 16 or later.)"

    static func devModeCtlPath() -> String { helperDir() + "/idevicedevmodectl" }

    /// Query Developer Mode for a USB-connected device. Returns .unknown for a
    /// device that isn't reachable over USB (e.g. Wi-Fi-only refreshes) so callers
    /// don't block on it.
    public static func developerMode(_ udid: String) -> DevMode {
        guard let out = try? run(devModeCtlPath(), ["-u", udid, "list"]) else { return .unknown }
        for line in out.split(separator: "\n") where line.contains(udid) {
            let l = line.lowercased()
            if l.contains("enabled") { return .enabled }
            if l.contains("disabled") { return .disabled }
            if l.contains("unsupported") || l.contains("not supported") { return .unsupported }
        }
        if out.lowercased().contains("unsupported") { return .unsupported }
        return .unknown
    }

    /// Make the "Developer Mode" row appear in Settings (it's hidden until a dev
    /// tool has connected). Best-effort; needs the device on USB.
    @discardableResult
    public static func revealDeveloperMode(_ udid: String) -> Bool {
        ((try? run(devModeCtlPath(), ["-u", udid, "reveal"])) != nil)
    }

    public enum DevModeEnable { case enabled, rebooting, needsManual, unknown }

    /// Try to turn Developer Mode ON directly. Uses `arm` (NOT `enable`): arm returns
    /// immediately after asking iOS to reboot into Developer Mode, whereas `enable`
    /// blocks ~100s waiting for the whole reboot/reconnect cycle (which looks like a
    /// hang). This SUCCEEDS only when the device is unlocked, trusted, and has NO
    /// passcode — iOS then reboots and, on unlock, prompts the user to confirm. With a
    /// passcode iOS refuses, and the tool reveals the Settings row instead; the user
    /// must flip it (there is NO API to open/navigate the device's Settings app). Call
    /// off the main thread. The full command output is logged for diagnosis.
    public static func tryEnableDeveloperMode(_ udid: String) -> DevModeEnable {
        guard let out = try? run(devModeCtlPath(), ["-u", udid, "arm"]) else { return .unknown }
        let l = out.lowercased()
        print("[SideStep] tryEnableDeveloperMode(arm): \(out.replacingOccurrences(of: "\n", with: " ⏎ "))")
        if l.contains("already enabled") || l.contains("successfully enabled") { return .enabled }
        if l.contains("armed") || l.contains("will reboot") || l.contains("waiting for reboot") { return .rebooting }
        if l.contains("passcode") || l.contains("on the device itself") { return .needsManual }
        return .unknown
    }

    static func ipInstallPath() -> String {
        if let p = ProcessInfo.processInfo.environment["IWISH_IPINSTALL"], !p.isEmpty { return p }
        return helperDir() + "/idevice_ipinstall"
    }

    /// The prebuilt beacon dylib injected into every app we install.
    static func beaconDylibPath() -> String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/beacon_payload.dat").path
        if FileManager.default.isReadableFile(atPath: bundled) { return bundled }
        return NSString(string: "~/altstore-fork/AltSign-SS/Helpers/beacon_payload.dat").expandingTildeInPath  // dev fallback
    }

    static func wifiEnablePath() -> String {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/idevice/idevice_wifienable").path
        if FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return NSString(string: "~/altstore-fork/AltSign-SS/Helpers/idevice/idevice_wifienable").expandingTildeInPath  // dev fallback
    }

    /// Best-effort: over the USB trusted session, turn on the device's "Show this
    /// device when on Wi-Fi" (lockdown EnableWifiConnections) so future beacon /
    /// direct-IP installs can open a trusted Wi-Fi session. The tool reads the value
    /// back to confirm the change stuck; only if it genuinely couldn't do we tell the
    /// user how to set it by hand — they should otherwise never see that message.
    static func enableWifiSync(_ udid: String, log: (String) -> Void) {
        let tool = wifiEnablePath()
        guard FileManager.default.isExecutableFile(atPath: tool) else { return }
        let out = (try? run(tool, [udid])) ?? ""
        if out.contains("WIFI-SYNC OK") {
            log("Wi-Fi updates are enabled on this device.")
        } else if out.contains("WIFI-SYNC MANUAL") {
            log("⚠️ Couldn’t turn on Wi-Fi updates for this device automatically. To enable wireless updates: keep it connected by USB, open Finder → click the device → General tab → tick “Show this iPhone/iPad when on Wi-Fi” → Apply. (USB installs keep working regardless.)")
        }
        // WIFI-SYNC SKIP / empty output: device isn't on USB, or tool missing — stay silent.
    }

    /// This Mac's own LAN IPv4 on the interface that would reach `facing` (the
    /// device IP), via the connected-UDP-socket getsockname trick. The beacon
    /// unicasts to this as its fast path; broadcast + Bonjour cover IP changes.
    static func localIPv4(facing: String?) -> String {
        let target = (facing?.isEmpty == false ? facing! : "8.8.8.8")
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        if fd < 0 { return "" }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = (53 as in_port_t).bigEndian
        inet_pton(AF_INET, target, &addr.sin_addr)
        let cr = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if cr != 0 { return "" }
        var local = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gr = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        if gr != 0 { return "" }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &local.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN))
        return String(cString: buf)
    }

    /// A user-facing name for a target device ("Ben's iPhone"), from the live device
    /// list or the last-seen cache; "your device" if we've never learned a name. Used
    /// in status text so we never mislabel an iPhone as an "iPad" (or vice-versa).
    public static func deviceLabel(_ udid: String) -> String {
        // Never surface a UDID as a name — not from the live list, nor from a cache an
        // older build may have poisoned with the UDID.
        func realName(_ s: String?) -> String? {
            guard let s, !s.isEmpty else { return nil }
            let looksLikeUDID = s.allSatisfy { $0.isHexDigit || $0 == "-" } && (s.count == 40 || (s.count == 25 && s.contains("-")))
            return looksLikeUDID ? nil : s
        }
        let n = realName(connectedDevices().first(where: { $0.udid == udid })?.name)
            ?? realName(DeviceIPCache.name(for: udid))
        return n ?? "your device"
    }

    /// This Mac's user-visible name, as the user set it in System Settings — via
    /// `scutil --get ComputerName` (falls back to the host name). Shown to the device
    /// so the install popup can say which Mac signed + installed the app.
    public static func computerName() -> String {
        if let out = try? run("/usr/sbin/scutil", ["--get", "ComputerName"]) {
            let s = out.trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { return s }
        }
        return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    }

    /// Best-effort clean app name (CFBundleDisplayName, else CFBundleName) from an
    /// `.ipa` or `.app`, WITHOUT signing or installing — so the install UI can say
    /// "Magnatune" instead of a raw file name like
    /// "gh-D704…-Magnatune-v1.0.2-unsigned". Falls back to the file's base name.
    public static func quickAppName(_ path: String) -> String {
        let fallback = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        func nameFrom(_ plist: String) -> String? {
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let v = try? run("/usr/libexec/PlistBuddy", ["-c", "Print :\(key)", plist]) {
                    let s = v.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { return s }
                }
            }
            return nil
        }
        if path.lowercased().hasSuffix(".app") {
            return nameFrom((path as NSString).appendingPathComponent("Info.plist")) ?? fallback
        }
        // .ipa: pull out just the top-level app's Info.plist (not framework plists).
        let fm = FileManager.default
        guard let listing = try? run("/usr/bin/unzip", ["-Z1", path]) else { return fallback }
        guard let entry = listing.split(separator: "\n").map(String.init).first(where: {
            $0.hasPrefix("Payload/") && $0.hasSuffix(".app/Info.plist")
                && $0.dropFirst("Payload/".count).filter({ $0 == "/" }).count == 1
        }) else { return fallback }
        let tmp = fm.temporaryDirectory.appendingPathComponent("ssname-\(UInt(bitPattern: path.hashValue))")
        try? fm.removeItem(at: tmp)
        try? fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        guard (try? run("/usr/bin/unzip", ["-o", "-j", path, entry, "-d", tmp.path])) != nil
        else { return fallback }
        return nameFrom(tmp.appendingPathComponent("Info.plist").path) ?? fallback
    }

    /// Connected iOS devices as (udid, name, conn) where conn is "usb" or "wifi".
    /// Empty if none / tooling missing.
    public static func connectedDevices() -> [(udid: String, name: String, conn: String)] {
        let helper = helperPath()
        let out: String
        do { out = try run(helper, ["list"]) }
        catch {
            print("[SideStep] connectedDevices: helper FAILED to launch (\(helper)): \(String(reflecting: error))")
            return []
        }
        print("[SideStep] connectedDevices: helper=\(helper)")
        print("[SideStep] connectedDevices: raw output = \(out.isEmpty ? "(empty)" : out.replacingOccurrences(of: "\n", with: " ⏎ "))")
        func isUDID(_ s: String) -> Bool {
            s.allSatisfy { $0.isHexDigit || $0 == "-" } && (s.count == 40 || (s.count == 25 && s.contains("-")))
        }
        var seen = Set<String>()
        return out.split(separator: "\n").compactMap { line -> (udid: String, name: String, conn: String)? in
            // Keep empty columns (omittingEmptySubsequences:false) so an empty name field
            // doesn't shift the conn value into the name slot.
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard let u = parts.first, isUDID(u), !seen.contains(u) else { return nil }
            seen.insert(u)
            let raw = parts.count > 1 ? parts[1] : ""
            let name = (raw.isEmpty || isUDID(raw)) ? "" : raw   // a UDID is not a name
            let conn = parts.count > 2 && !parts[2].isEmpty ? parts[2] : "usb"  // older helpers omit the column
            if !name.isEmpty { DeviceIPCache.rememberName(u, name: name) }  // only cache REAL names
            return (u, name, conn)
        }
    }

    // MARK: source + download

    public static func parseSource(_ data: Data) -> [SourceApp] {
        (try? JSONDecoder().decode(AltSource.self, from: data))?.apps ?? []
    }
    public static func fetchSource(_ urlString: String) async throws -> [SourceApp] {
        guard let url = URL(string: urlString) else { throw SideErr.fail("bad source URL") }
        let (data, _) = try await Net.api.data(from: url)
        return parseSource(data)
    }
    /// Read an AltStore-format source from a local .json file.
    public static func loadSourceFile(_ path: String) throws -> [SourceApp] {
        let apps = parseSource(try Data(contentsOf: URL(fileURLWithPath: path)))
        if apps.isEmpty { throw SideErr.fail("no apps found (is this an AltStore-format source JSON?)") }
        return apps
    }
    /// Download + install one app from a parsed source (works regardless of where the catalog came from).
    @discardableResult
    public static func installSourceApp(account: ALTAccount, session: ALTAppleAPISession,
                                        app: SourceApp, iPadUDID: String,
                                        confirm: @escaping (_ app: String, _ bundleID: String) async -> Bool = { _, _ in true },
                                        log: @escaping (String) -> Void,
                                        onProgress: @escaping @Sendable (_ received: Int64, _ total: Int64) -> Void = { _, _ in },
                                        onInstall: @escaping @Sendable (_ percent: Int, _ phase: String) -> Void = { _, _ in }) async throws -> String {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("isl-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let appPath = try await downloadAndUnzipApp(app.downloadURL, into: work, log: log, onProgress: onProgress)
        return try await install(account: account, session: session, appPath: appPath.path,
                                 source: app.downloadURL, iPadUDID: iPadUDID, confirm: confirm, log: log, onInstall: onInstall)
    }

    /// Download a file to `dest`, reporting byte progress as it goes. Uses a download
    /// delegate (not `URLSession.download(from:)`, which reports nothing until it
    /// finishes) so callers can drive a determinate progress bar + ETA. `onProgress`
    /// is called with (bytesReceived, bytesExpected); bytesExpected is -1 when the
    /// server sends no Content-Length.
    public static func downloadFile(from url: URL, to dest: URL,
                                    onProgress: @escaping @Sendable (_ received: Int64, _ total: Int64) -> Void) async throws {
        // Drive the download from a dedicated URLSession whose *session* delegate gets the
        // progress callbacks. A task-specific delegate on URLSession.shared
        // (download(from:delegate:)) does NOT reliably deliver didWriteData — which is why
        // the bar never moved — so we own the session and invalidate it when done.
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = DownloadProgressDelegate(dest: dest, onProgress: onProgress, cont: cont)
            let session = URLSession(configuration: Net.downloadConfiguration(), delegate: delegate, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }

    /// Download an IPA and unzip it, returning the path to the .app inside Payload/.
    static func downloadAndUnzipApp(_ urlString: String, into work: URL, log: @escaping (String) -> Void,
                                    onProgress: @escaping @Sendable (_ received: Int64, _ total: Int64) -> Void = { _, _ in }) async throws -> URL {
        guard let url = URL(string: urlString) else { throw SideErr.fail("bad download URL") }
        log("Downloading \(url.lastPathComponent)…")
        let ipa = work.appendingPathComponent("dl.ipa")
        try await downloadFile(from: url, to: ipa, onProgress: onProgress)
        // Verify the download is a whole, readable .ipa before we unzip+re-sign it. A
        // truncated GitHub/CDN transfer (or an HTML error page served in its place) is the
        // classic cause of a later "Could not extract archive" on the device.
        try verifyArchive(ipa.path)
        try run("/usr/bin/unzip", ["-q", ipa.path, "-d", work.path], okStatuses: [0, 1])
        let payload = work.appendingPathComponent("Payload")
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: payload.path)) ?? []
        guard let appName = apps.first(where: { $0.hasSuffix(".app") }) else { throw SideErr.fail("no .app in IPA") }
        return payload.appendingPathComponent(appName)
    }

    // MARK: the pipeline

    /// Provision + sign + install the .app at `appPath`. Records it for refresh.
    /// `source` is what refresh will re-install from (an https IPA URL or the local .app path).
    @discardableResult
    /// Ensure a usable dev cert for the account+team. Reuses a persisted cert if it's still
    /// valid on Apple's side; only rotates (revoke+new) when there isn't one — so re-signing
    /// one app never invalidates the account's other apps.
    static func provisionCertificate(account: ALTAccount, session: ALTAppleAPISession, team: ALTTeam,
                                     log: @escaping (String) -> Void) async throws -> ALTCertificate {
        let api = ALTAppleAPI.sharedAPI
        let existing: [ALTCertificate] = try await cont { api.fetchCertificates(for: team, session: session, completionHandler: $0) }
        if let stored = CertStore.load(for: account.appleID), stored.privateKey != nil,
           existing.contains(where: { $0.serialNumber == stored.serialNumber }) {
            log("reusing existing certificate")
            return stored
        }
        log("issuing a new certificate…")
        // Free teams allow exactly ONE dev cert, so we must revoke the old ones to stay under the
        // limit. Paid teams (e.g. a company team) can hold many certs and those belong to other
        // developers/machines — NEVER blanket-revoke them; just add ours alongside.
        if team.type == .free {
            for old in existing {
                _ = try? await withCheckedThrowingContinuation { (cc: CheckedContinuation<Bool, Error>) in
                    api.revoke(old, for: team, session: session) { ok, e in ok ? cc.resume(returning: true) : cc.resume(throwing: e ?? SideErr.fail("revoke")) }
                }
            }
        }
        let newCert: ALTCertificate = try await cont { api.addCertificate(machineName: "SideStep", to: team, session: session, completionHandler: $0) }
        // submitDevelopmentCSR returns metadata + our key but not cert bytes; fetch list + match by serial.
        let all: [ALTCertificate] = try await cont { api.fetchCertificates(for: team, session: session, completionHandler: $0) }
        guard let cert = all.first(where: { $0.serialNumber == newCert.serialNumber }) else { throw SideErr.fail("new cert not in list") }
        cert.privateKey = newCert.privateKey
        CertStore.save(cert, for: account.appleID)
        return cert
    }

    /// Refresh each saved account's team list once, in the background (no device / no signing).
    /// Populates the per-account team picker and lets the refresh daemon honor the chosen team.
    public static func populateTeamsInBackground() {
        Task.detached(priority: .utility) {
            for appleID in AccountStore.appleIDs {
                guard let (a, s) = AccountStore.session(for: appleID) else { continue }
                let teams = await fetchTeamInfos(account: a, session: s)
                if !teams.isEmpty { AccountStore.setTeams(appleID, teams) }
            }
        }
    }

    /// Every team an Apple ID belongs to, as persistable TeamInfo.
    public static func fetchTeamInfos(account: ALTAccount, session: ALTAppleAPISession) async -> [TeamInfo] {
        guard let teams: [ALTTeam] = try? await cont({ ALTAppleAPI.sharedAPI.fetchTeams(for: account, session: session, completionHandler: $0) }) else { return [] }
        return teams.map { TeamInfo(id: $0.identifier, name: $0.name, type: $0.type.rawValue) }
    }

    /// Resolve which ALTTeam to sign with: the user's saved choice if present, else the old
    /// free-preferring default (keeps single-team / pre-existing accounts working unchanged).
    static func resolveTeam(for account: ALTAccount, from teams: [ALTTeam]) -> ALTTeam? {
        if let id = AccountStore.chosenTeamID(for: account.appleID),
           let t = teams.first(where: { $0.identifier == id }) { return t }
        return teams.first(where: { $0.type == .free }) ?? teams.first
    }

    @discardableResult
    public static func install(account: ALTAccount, session: ALTAppleAPISession,
                               appPath: String, source: String, iPadUDID: String,
                               github: (repo: String, tag: String)? = nil,
                               confirm: @escaping (_ app: String, _ bundleID: String) async -> Bool = { _, _ in true },
                               log: @escaping (String) -> Void,
                               onInstall: @escaping @Sendable (_ percent: Int, _ phase: String) -> Void = { _, _ in }) async throws -> String {
        // One install at a time PER DEVICE (see InstallGate): the beacon updater and the
        // RefreshDaemon must never install to the same device at once ("Coordinator superseded"),
        // but different devices proceed in parallel. Then the Apple-ID gate for the Apple-API +
        // signing phase, released just before the device-install phase.
        await InstallGate.devices.acquire(iPadUDID)
        defer { Task { await InstallGate.devices.release(iPadUDID) } }
        let acctKey = InstallGate.accountKey(account.appleID)
        await InstallGate.accounts.acquire(acctKey)
        var acctHeld = true
        func releaseAccount() {
            guard acctHeld else { return }
            acctHeld = false
            Task { await InstallGate.accounts.release(acctKey) }
        }
        defer { releaseAccount() }
        // Anti-piracy screening (before any Apple API work, and before we rewrite the
        // bundle id): refuse known pirate sources/files outright; confirm a known paid app.
        switch Blocklist.shared.screen(appPath: appPath, origin: source) {
        case .allow: break
        case .block(let why):
            throw SideErr.fail("🚫 \(why) SideStep won't sideload pirated apps.")
        case .warnPaid(let app, let bid):
            if await confirm(app, bid) { log("\(app): user confirmed they have the rights — continuing") }
            else { throw SideErr.fail("Install cancelled — \(app) looks like a paid App Store app.") }
        }

        // ── Downgrade guard (runs BEFORE any device work — critical) ──────────────────────
        // The device install below terminates the running app as its FIRST step, then preflights
        // on-device. So a stale/incompatible build kills the app the user is using *before* it
        // fails. Root-caused from a real incident: a shared per-bundle cache got clobbered back to
        // an old Magnatune v1.0.2 (MinimumOSVersion 17.0) by another device's pinned install, and
        // that stale build was then reinstalled over the working v1.0.7 on an iOS-15 phone — each
        // attempt killed the running app, then failed `DeviceOSVersionTooLow`, then retried in a
        // loop. Refuse to install a build OLDER than the one we already recorded as installed on
        // THIS device, before touching Apple's API or the device — so no app is ever killed for it.
        // (Matched by origBundleID+udid because the team-scoped installedBundleID isn't known until
        // the team is fetched below; a genuine upgrade or equal version passes straight through.)
        let incomingPlist = (appPath as NSString).appendingPathComponent("Info.plist")
        let incomingVersion = plistValue("CFBundleShortVersionString", incomingPlist) ?? ""
        let incomingOrigBundle = plistValue("CFBundleIdentifier", incomingPlist) ?? ""
        if !incomingVersion.isEmpty, !incomingOrigBundle.isEmpty,
           let priorInstall = Tracked.all().first(where: { $0.origBundleID == incomingOrigBundle && $0.udid == iPadUDID }),
           !priorInstall.version.isEmpty,
           isNewerVersion(priorInstall.version, than: incomingVersion) {
            let where_ = deviceLabel(iPadUDID)
            let msg = "\(priorInstall.name.isEmpty ? incomingOrigBundle : priorInstall.name): skipping — this build is \(incomingVersion) but \(where_) already has the newer \(priorInstall.version). Refusing to downgrade (a stale build must not replace a working install)."
            log(msg)
            throw SideErr.fail(msg)
        }

        let api = ALTAppleAPI.sharedAPI

        let teams: [ALTTeam] = try await cont { api.fetchTeams(for: account, session: session, completionHandler: $0) }
        guard let team = resolveTeam(for: account, from: teams) else { throw SideErr.fail("No teams on this Apple ID") }
        // Use the device's real name in all status text (and in the portal registration)
        // so we never say "iPad" when installing to an iPhone. Apple's device *type* is
        // left as .iPad — the proven value that installs to iPhones and iPads alike; only
        // the label the user reads is corrected.
        let devLabel = deviceLabel(iPadUDID)
        let registerName = devLabel == "your device" ? "iOS device" : devLabel
        log("Team: \(team.name). Registering \(devLabel)…")
        // Keep the registration error — Apple returns 5405 ("maximum number of
        // registered devices") here, and we must surface it rather than sign an
        // app the device isn't provisioned for and falsely report success.
        let regError: Error? = await withCheckedContinuation { (c: CheckedContinuation<Error?, Never>) in
            api.registerDevice(name: registerName, identifier: iPadUDID, type: .iPad, team: team, session: session) { _, err in c.resume(returning: err) }
        }

        let cert = try await provisionCertificate(account: account, session: session, team: team, log: log)

        // stage a copy, derive a team-unique bundle id from the app itself
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("sidestep-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let appCopy = work.appendingPathComponent("app.app")
        try fm.copyItem(at: URL(fileURLWithPath: appPath), to: appCopy)
        let plist = appCopy.appendingPathComponent("Info.plist").path
        let displayName = plistValue("CFBundleDisplayName", plist) ?? plistValue("CFBundleName", plist)
            ?? (appPath as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
        let origBundleID = plistValue("CFBundleIdentifier", plist) ?? "app"
        let appVersion = plistValue("CFBundleShortVersionString", plist) ?? ""
        let bundleID = "com.sidestep.\(sanitize(displayName)).\(team.identifier)".lowercased()

        // Cache a copy of the app so future refreshes never need the original json/ipa/URL.
        let cacheDir = SideStepSupportDir + "/apps"
        try? fm.createDirectory(atPath: cacheDir, withIntermediateDirectories: true)
        let cachePath = cacheDir + "/\(sanitize(bundleID)).app"
        if URL(fileURLWithPath: appPath).resolvingSymlinksInPath().path != URL(fileURLWithPath: cachePath).resolvingSymlinksInPath().path {
            try? fm.removeItem(atPath: cachePath)
            try? fm.copyItem(atPath: appPath, toPath: cachePath)
        }
        log("Creating App ID + profile for \(displayName)…")

        let existing = try await api.fetchAppIDs(for: team, session: session)
        let appID: ALTAppID
        if let f = existing.first(where: { $0.bundleIdentifier == bundleID }) { appID = f }
        else { appID = try await api.addAppID(withName: "\(displayName) (SideStep)", bundleIdentifier: bundleID, team: team, session: session) }
        let profile = try await api.fetchProvisioningProfile(for: appID, deviceType: .iPad, team: team, session: session)
        // If the target device isn't in the profile, iOS will reject the install on
        // device with 0xe8008015 ("no valid provisioning profile") and show the user a
        // misleading "integrity could not be verified" — even though SideStep signed
        // fine. Catch it here with the real reason instead of reporting a false success.
        if !profile.deviceIDs.contains(where: { $0.caseInsensitiveCompare(iPadUDID) == .orderedSame }) {
            let devName = connectedDevices().first(where: { $0.udid == iPadUDID })?.name
                ?? DeviceIPCache.name(for: iPadUDID) ?? ""
            let regText = (regError.map { "\($0.localizedDescription) \(String(describing: $0))" } ?? "").lowercased()
            if isDeviceLimitError(regText) {
                let others = AccountStore.records().map { $0.appleID }.filter { $0 != account.appleID }
                log("device \(iPadUDID) not provisioned — Apple device limit reached on \(account.appleID)")
                throw SideErr.deviceLimit(appleID: account.appleID, deviceName: devName, bundleID: origBundleID, others: others)
            }
            throw SideErr.fail("\(devName.isEmpty ? "This device" : "“\(devName)”") isn’t registered with \(account.appleID), so iOS won’t install this app on it. Connect it once by USB and try again."
                + (regError.map { " (\($0.localizedDescription))" } ?? ""))
        }
        // Machine-readable expiry of the NEW signing, forwarded to the device as an
        // EXPIRES line so its beacon popup can show "update pending, valid until <date>".
        let expiryFmt = DateFormatter(); expiryFmt.dateFormat = "yyyy-MM-dd"
        log("PROFILE_EXPIRES \(expiryFmt.string(from: profile.expirationDate))")
        log("Signing \(displayName)… (profile exp \(profile.expirationDate))")

        try run("/usr/libexec/PlistBuddy", ["-c", "Set :CFBundleIdentifier \(bundleID)", plist])

        // App extensions (PlugIns/*.appex) must (a) carry a CFBundleIdentifier that NESTS
        // under the rewritten main id and (b) be provisioned with their OWN App ID + profile.
        // Rewriting only the main id (above) leaves e.g. com.johnbuckman.stayontrack.widgets
        // no longer a child of com.sidestep.stayontrack.<team>, and iOS then refuses the
        // whole install: "Failed to set app extension placeholders …" (IXErrorDomain 2).
        // So: for each extension, re-id it to <newMain>.<suffix>, register+provision it, and
        // hand every profile to the signer (which matches each profile to its bundle by id).
        var profiles: [ALTProvisioningProfile] = [profile]
        let plugins = appCopy.appendingPathComponent("PlugIns")
        let exts = (try? fm.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "appex" }) ?? []
        for ext in exts {
            let extPlist = ext.appendingPathComponent("Info.plist").path
            guard let extOrig = plistValue("CFBundleIdentifier", extPlist) else { continue }
            // Suffix relative to the ORIGINAL main id (fallback: the last component) so a
            // multi-level id like com.acme.app.watch.widget keeps its shape under the new root.
            let suffix = extOrig.hasPrefix(origBundleID + ".")
                ? String(extOrig.dropFirst(origBundleID.count + 1))
                : (extOrig as NSString).lastPathComponent
            let extNewID = "\(bundleID).\(suffix)".lowercased()
            try run("/usr/libexec/PlistBuddy", ["-c", "Set :CFBundleIdentifier \(extNewID)", extPlist])
            let extAppID: ALTAppID
            if let f = existing.first(where: { $0.bundleIdentifier == extNewID }) { extAppID = f }
            else { extAppID = try await api.addAppID(withName: "\(sanitize(displayName)) \(sanitize(suffix)) SideStep",
                                                     bundleIdentifier: extNewID, team: team, session: session) }
            let extProfile = try await api.fetchProvisioningProfile(for: extAppID, deviceType: .iPad, team: team, session: session)
            profiles.append(extProfile)
            log("extension: \(extOrig) → \(extNewID)")
        }

        // Instrument with the wireless self-updater (best-effort) BEFORE signing,
        // so zsign covers the injected dylib. Disable with IWISH_NO_BEACON.
        if ProcessInfo.processInfo.environment["IWISH_NO_BEACON"] == nil {
            let macIP = localIPv4(facing: hintIP() ?? DeviceIPCache.ip(for: iPadUDID))
            // "how found" + update mode, for the on-device overlay.
            let via: String = github.map { "GitHub — \($0.repo)" }
                ?? (source.hasPrefix("http") ? "AltStore — \(source)"
                    : (source.isEmpty ? "File" : "File — \((source as NSString).lastPathComponent)"))
            let auto = github != nil || source.hasPrefix("http")
            BeaconInjector.instrument(appDir: appCopy, dylibSource: beaconDylibPath(),
                                      macIP: macIP, udid: iPadUDID, bundleID: bundleID,
                                      updateInterval: team.type == .free ? 86400 : 7 * 86400,
                                      foundVia: via, autoUpdates: auto, log: log)
        }

        let signer = ALTSigner(team: team, certificate: cert)
        _ = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Bool, Error>) in
            _ = signer.signApp(at: appCopy, provisioningProfiles: profiles) { ok, e in ok ? c.resume(returning: true) : c.resume(throwing: e ?? SideErr.fail("signApp")) }
        }
        // Apple-API work, the shared signed-app cache and signing are done — let another install
        // on this Apple ID (to a different device) start while this one talks to its device.
        releaseAccount()
        // A USB device with Developer Mode off will reject the install with a
        // cryptic AMFI error — catch it here and tell the user exactly what to do.
        if developerMode(iPadUDID) == .disabled {
            revealDeveloperMode(iPadUDID)   // make the Settings row appear
            throw SideErr.fail("Developer Mode is turned off on this device. \(developerModeHelp) "
                + "(I’ve made the Developer Mode menu appear — enable it, then install again.)")
        }

        log("Installing on \(devLabel)…")

        let payload = work.appendingPathComponent("Payload")
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        try fm.moveItem(at: appCopy, to: payload.appendingPathComponent("\(sanitize(displayName)).app"))
        let ipa = work.appendingPathComponent("out.ipa")
        try run("/usr/bin/zip", ["-qXr9", ipa.path, "Payload"], cwd: work)
        // The re-zip can silently truncate if the disk fills; verify the archive we're
        // about to upload is whole, so a packaging failure surfaces HERE (with a clear
        // cause) instead of as installd's opaque "Could not extract archive".
        try verifyArchive(ipa.path)
        // Debug aid: keep a copy of the signed IPA for inspection.
        if let keep = ProcessInfo.processInfo.environment["IWISH_KEEP_IPA"], !keep.isEmpty {
            try? fm.removeItem(atPath: keep)
            try? fm.copyItem(at: ipa, to: URL(fileURLWithPath: keep))
            log("kept signed ipa at \(keep)")
        }

        // Route by the device's ACTUAL connection type — not by whether a beacon IP
        // happens to be known. A device present on USB installs over usbmux (no network
        // pairing needed, always reliable); only a Wi-Fi-only device needs direct-IP.
        // (The beacon still hands over its IP — Sideloader.beaconIP — for the Wi-Fi case.)
        let conn = connectedDevices().first(where: { $0.udid == iPadUDID })?.conn
        // On USB we hold a trusted session — use it to switch on the device's
        // "Show when on Wi-Fi" flag so future wireless updates work with no manual step.
        if conn == "usb" { enableWifiSync(iPadUDID, log: log) }
        let envIP = hintIP()   // the triggering beacon's IP (task-local), or IWISH_IP from the CLI
        // A manual Refresh has no beacon to hand over the device IP, so fall back to the
        // last IP we learned from this device's beacon — lets a Wi-Fi-only device refresh
        // on demand, not only when it beacons.
        let targetIP = envIP ?? DeviceIPCache.ip(for: iPadUDID)
        // The helper streams `>>> PROGRESS <pct> <phase>` while it copies the IPA to the
        // device and while installation_proxy installs it — route those to the progress
        // bar and everything else to the normal log.
        func installLine(_ line: String) {
            if line.hasPrefix(">>> PROGRESS ") {
                let rest = line.dropFirst(">>> PROGRESS ".count)
                let parts = rest.split(separator: " ", maxSplits: 1)
                if let pct = parts.first.flatMap({ Int($0) }) {
                    onInstall(pct, parts.count > 1 ? String(parts[1]) : "Installing")
                }
            } else {
                log(line)
            }
        }
        func usbInstall() throws {
            // The AFC upload can hit a transient stall — most visibly ">>> INSTALL FAILED:
            // afc write" partway through a large IPA, seen installing big apps back-to-back
            // before the device's AFC service has settled from the previous copy. Retry a few
            // times: each attempt re-runs the helper, which opens a FRESH lockdown+AFC session
            // and reopens the staging file WRONLY (O_TRUNC), so a half-written file from the
            // failed attempt is overwritten cleanly. Only transient AFC/lockdown failures are
            // retried (see isRetryableInstallFailure); signing/verification errors fail fast.
            let maxAttempts = 3
            var reason = ""
            for attempt in 1...maxAttempts {
                // Pass the expected bundle id so the helper verifies against installd's own
                // app list before claiming INSTALL OK — a "Complete" that didn't actually land
                // (e.g. Developer Mode off) then fails honestly instead of writing a phantom
                // tracked-app record.
                let r = try runStreaming(helperPath(), ["install", iPadUDID, ipa.path, bundleID], cwd: work, onLine: installLine)
                if r.contains("INSTALL OK") { return }
                reason = Sideloader.installFailReason(r)
                guard attempt < maxAttempts, Sideloader.isRetryableInstallFailure(reason) else { break }
                log("Install attempt \(attempt) failed (\(reason)) — retrying…")
                onInstall(0, "Retrying")
                Thread.sleep(forTimeInterval: 1.5)
            }
            // The post-install verify couldn't find the app on the device — most often
            // Developer Mode being off (the USB pre-check catches the common case, but a
            // Wi-Fi-listed device answers the pre-check as .unknown and reaches here). Give
            // the actionable instruction instead of a bare "not present".
            if reason.lowercased().contains("developer mode") {
                revealDeveloperMode(iPadUDID)
                throw SideErr.fail("The app didn’t actually install on this device — Developer Mode may be turned off. \(developerModeHelp) (\(reason))")
            }
            throw SideErr.fail("Install failed: \(reason)")
        }
        if conn == "usb" {
            // USB (usbmux) — reliable, no network pairing needed.
            try usbInstall()
        } else if let ip = targetIP {
            // Direct-IP install: connect straight to the device's IP (beacon-supplied or
            // remembered), bypassing usbmux's flaky Bonjour discovery.
            log("Installing by direct IP \(ip)…")
            // 4th arg = expected bundle id: the helper confirms it against installd's app list
            // before reporting DIRECT-IP INSTALL OK, so a Wi-Fi install that didn't really land
            // (Developer Mode off, install rejected) can't be recorded as a success.
            let ipOut = try runStreaming(ipInstallPath(), [iPadUDID, ip, ipa.path, bundleID], cwd: work, onLine: installLine)
            if !ipOut.contains("DIRECT-IP INSTALL OK") {
                if connectedDevices().contains(where: { $0.udid == iPadUDID }) {
                    // Still reachable via usbmux (cable, or Wi-Fi-listed) — let it route.
                    log("Direct-IP failed; device is in the device list — falling back to usbmux…")
                    try usbInstall()
                } else {
                    if let hint = Sideloader.wifiPairingHint(ipOut) { throw SideErr.fail(hint) }
                    // A Wi-Fi/direct-IP install can't pre-check Developer Mode (the device
                    // isn't on USB), so the post-install verify is where a dev-mode-off device
                    // reveals itself — the app never lands. Surface the fix, not "not present".
                    if ipOut.lowercased().contains("developer mode") {
                        throw SideErr.fail("The app didn’t actually install on this device — Developer Mode may be turned off. \(developerModeHelp)")
                    }
                    throw SideErr.fail("Wi-Fi install failed. Make sure the device is unlocked and on the same network, then try again. (\(Sideloader.installFailReason(ipOut)))")
                }
            }
        } else if connectedDevices().contains(where: { $0.udid == iPadUDID }) {
            // In the usbmux list (Wi-Fi sync) but we have no IP for it — let usbmux route it.
            try usbInstall()
        } else {
            // Not on USB, not in the device list, no remembered IP — we can't reach it.
            throw SideErr.fail("Can’t reach this device to update it. Open \(displayName) on the device once so it checks in over Wi-Fi, or connect it by USB — then tap Refresh again.")
        }

        // Prefer the live USB/Wi-Fi listing; fall back to a name remembered from a
        // prior USB connection or beacon, so a Wi-Fi-only install still shows a real
        // name instead of the raw UDID.
        let deviceName = connectedDevices().first(where: { $0.udid == iPadUDID })?.name
            ?? DeviceIPCache.name(for: iPadUDID) ?? ""
        var rec = TrackedApp(name: displayName, origBundleID: origBundleID, source: cachePath,
                             installedBundleID: bundleID, appleID: account.appleID, udid: iPadUDID,
                             deviceName: deviceName, validityDays: team.type == .free ? 7 : 365,
                             appIDIdentifier: appID.identifier, lastInstalled: Date().timeIntervalSince1970)
        rec.version = appVersion
        rec.origin = source   // how it was found (http source URL, or the .ipa/.app path)
        if let github { rec.githubRepo = github.repo; rec.githubTag = github.tag }
        else if let (repo, tag) = GitHub.repoAndTag(fromReleaseURL: source) {
            // Installed directly from a GitHub release-asset URL (e.g. an AltStore catalog entry)
            // rather than the by-repo flow — record the repo so refreshes track NEW releases
            // instead of re-downloading this exact pinned URL forever.
            rec.githubRepo = repo; rec.githubTag = tag
        }
        Tracked.upsert(rec)
        AppIconCache.extract(fromApp: cachePath, bundleID: bundleID)   // best-effort icon for the UI
        try? fm.removeItem(at: work)
        log("found via: \(rec.foundVia) — \(rec.autoUpdates ? "app keeps up to date" : "one-time install")")
        return "✅ Installed \(displayName)."
    }

    /// Install a chosen app from an AltStore-format source URL.
    @discardableResult
    public static func installFromSource(account: ALTAccount, session: ALTAppleAPISession,
                                         sourceURL: String, bundleIdentifier: String, iPadUDID: String,
                                         log: @escaping (String) -> Void) async throws -> String {
        let apps = try await fetchSource(sourceURL)
        guard let app = apps.first(where: { $0.bundleIdentifier == bundleIdentifier }) ?? apps.first else { throw SideErr.fail("app not found in source") }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("sidestep-dl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let appPath = try await downloadAndUnzipApp(app.downloadURL, into: work, log: log)
        return try await install(account: account, session: session, appPath: appPath.path,
                                 source: app.downloadURL, iPadUDID: iPadUDID, log: log)
    }

    /// Install from a local .ipa (or .app) file.
    @discardableResult
    public static func installFromIPA(account: ALTAccount, session: ALTAppleAPISession,
                                      filePath: String, iPadUDID: String,
                                      github: (repo: String, tag: String)? = nil,
                                      confirm: @escaping (_ app: String, _ bundleID: String) async -> Bool = { _, _ in true },
                                      log: @escaping (String) -> Void,
                                      onInstall: @escaping @Sendable (_ percent: Int, _ phase: String) -> Void = { _, _ in }) async throws -> String {
        if filePath.hasSuffix(".app") {
            return try await install(account: account, session: session, appPath: filePath, source: filePath, iPadUDID: iPadUDID, github: github, confirm: confirm, log: log, onInstall: onInstall)
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("isl-ipa-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try verifyArchive(filePath)   // a corrupt local .ipa fails here, legibly, not on-device
        try run("/usr/bin/unzip", ["-q", filePath, "-d", work.path], okStatuses: [0, 1])
        let payload = work.appendingPathComponent("Payload")
        let apps = (try? FileManager.default.contentsOfDirectory(atPath: payload.path)) ?? []
        guard let appName = apps.first(where: { $0.hasSuffix(".app") }) else { throw SideErr.fail("no .app inside the IPA") }
        return try await install(account: account, session: session,
                                 appPath: payload.appendingPathComponent(appName).path,
                                 source: filePath, iPadUDID: iPadUDID, github: github, confirm: confirm, log: log, onInstall: onInstall)
    }

    /// Install the newest `.ipa` from a GitHub repo's releases, remembering the repo
    /// so the daily check + every refresh keep it on the latest release.
    @discardableResult
    public static func installFromGitHub(account: ALTAccount, session: ALTAppleAPISession,
                                         repo: String, iPadUDID: String,
                                         log: @escaping (String) -> Void,
                                         onProgress: @escaping @Sendable (_ received: Int64, _ total: Int64) -> Void = { _, _ in }) async throws -> String {
        guard let rel = await GitHub.latestIPA(repo: repo) else { throw SideErr.fail("no .ipa release found in \(repo)") }
        log("GitHub: \(repo) latest is \(rel.tag) (\(rel.ipaName)) — downloading…")
        let ipa = try await GitHub.downloadIPA(rel, onProgress: onProgress)
        defer { try? FileManager.default.removeItem(atPath: ipa) }
        return try await installFromIPA(account: account, session: session, filePath: ipa,
                                        iPadUDID: iPadUDID, github: (repo, rel.tag), log: log)
    }

    /// Free vs paid team info for an account (for showing 7-day vs 1-year).
    public static func accountTeamInfo(account: ALTAccount, session: ALTAppleAPISession) async -> (type: Int, name: String)? {
        guard let teams: [ALTTeam] = try? await cont({ ALTAppleAPI.sharedAPI.fetchTeams(for: account, session: session, completionHandler: $0) }),
              let team = resolveTeam(for: account, from: teams) else { return nil }
        return (team.type.rawValue, team.name)
    }

    /// A WORKING session for this Apple ID: the saved one if it still validates,
    /// otherwise a silent re-login with the Keychain-stored password (so the user
    /// doesn't have to retype anything). Returns nil if there's no saved account,
    /// or if the re-login fails or is paused by ReauthGate (e.g. it needs a 2-factor code).
    /// `userInitiated`: the user asked for this action, so a network backoff in ReauthGate is skipped
    /// (a pause that needs an interactive sign-in still applies).
    static func ensureSession(_ appleID: String, userInitiated: Bool = false, log: (String) -> Void) async -> (ALTAccount, ALTAppleAPISession)? {
        // Parallel installs on one Apple ID must not each run a session check / silent re-login.
        // (Never called while install() holds this gate, so no self-deadlock.)
        let key = InstallGate.accountKey(appleID)
        await InstallGate.accounts.acquire(key)
        defer { Task { await InstallGate.accounts.release(key) } }
        // While automatic sign-in is paused the saved session is known to be dead: skip the
        // anisette fetch and the session check instead of asking Apple again on every call.
        if case let .blocked(why) = ReauthGate.check(appleID, userInitiated: userInitiated) {
            log("\(appleID): not signing in automatically — \(why)")
            return nil
        }
        guard let pair = AccountStore.session(for: appleID) else { log(AccountStore.sessionFailureReason(for: appleID)); return nil }
        let teams: [ALTTeam]? = try? await cont { ALTAppleAPI.sharedAPI.fetchTeams(for: pair.0, session: pair.1, completionHandler: $0) }
        if teams != nil { return pair }   // saved session still good
        log("session for \(appleID) expired")
        return await unattendedReauth(appleID, userInitiated: userInitiated, log: log)
    }

    /// Silent re-login with the Keychain-stored password, throttled by ReauthGate.
    /// Never offers a 2-factor code: Apple pushes the code to the trusted devices during the
    /// sign-in itself, so a re-login that needs 2FA is tried once and then left to the user.
    static func unattendedReauth(_ appleID: String, userInitiated: Bool = false, log: (String) -> Void) async -> (ALTAccount, ALTAppleAPISession)? {
        if case let .blocked(why) = ReauthGate.begin(appleID, userInitiated: userInitiated) {
            log("\(appleID): not signing in automatically — \(why)")
            return nil
        }
        guard let pw = Keychain.password(for: appleID) else {
            log("\(appleID): can’t re-authenticate — \(ReauthGate.finish(appleID, error: SideErr.fail("no saved password")))")
            return nil
        }
        log("\(appleID): signing in again with the saved password…")
        do {
            let r: (ALTAccount, ALTAppleAPISession) = try await withCheckedThrowingContinuation { c in
                Anisette.authenticate(appleID: appleID, password: pw,
                    verificationHandler: nil,   // unattended: nobody can enter a code → .requiresTwoFactorAuthentication
                    completionHandler: { a, s, e in if let a, let s { c.resume(returning: (a, s)) } else { c.resume(throwing: e ?? SideErr.fail("reauth")) } })
            }
            ReauthGate.finish(appleID, error: nil)
            AccountStore.add(account: r.0, session: r.1)
            return r
        } catch {
            log("\(appleID): can’t re-authenticate — \(ReauthGate.finish(appleID, error: error))")
            return nil
        }
    }

    /// Install a tracked app (known from any device) onto a DIFFERENT device, from
    /// whatever source it originally came from. Used by the on-device installer to
    /// copy an app you have on another device onto this one, over Wi-Fi.
    @discardableResult
    public static func installTracked(_ t: TrackedApp, onUDID udid: String,
                                      account: ALTAccount, session: ALTAppleAPISession,
                                      log: @escaping (String) -> Void) async throws -> String {
        if !t.githubRepo.isEmpty {
            return try await installFromGitHub(account: account, session: session, repo: t.githubRepo, iPadUDID: udid, log: log)
        }
        if t.origin.hasPrefix("http") {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("isl-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let appPath = try await downloadAndUnzipApp(t.origin, into: work, log: log)
            return try await install(account: account, session: session, appPath: appPath.path, source: t.origin, iPadUDID: udid, log: log)
        }
        return try await installFromIPA(account: account, session: session, filePath: t.source, iPadUDID: udid, log: log)
    }

    /// Re-sign + (WiFi/USB) re-install one tracked app on its device.
    @discardableResult
    /// True when a beacon-triggered reinstall of `t` would be pointless: the installed
    /// signature is still fresh (installed < 24h ago) AND the app's content hasn't changed.
    /// The device beacons on every launch — including right after a manual install — so
    /// without this a just-installed app gets needlessly re-signed and reinstalled, which is
    /// what left the triggering app's popup churning on "Still updating…". A GitHub app counts
    /// as CHANGED (→ not redundant) when its latest release tag differs from the installed one;
    /// local/file and http-source apps have nothing new to pull inside a 24h window (the daily
    /// sweep still catches genuine source updates), so a fresh install is treated as redundant.
    /// Only gates the automatic beacon path — a manual Refresh always reinstalls on demand.
    public static func beaconReinstallIsRedundant(_ t: TrackedApp) async -> Bool {
        guard let li = t.lastInstalled, Date().timeIntervalSince1970 - li < 24 * 3600 else { return false }
        if !t.githubRepo.isEmpty,
           // Cached briefly: a device re-beacons on every launch, so back-to-back beacons for the
           // same app collapse to one GitHub probe. 60s keeps a just-published release fresh enough.
           let rel = await GitHub.latestIPA(repo: t.githubRepo, maxAge: 60), rel.tag != t.githubTag {
            return false   // a newer release exists → the ipa changed → reinstall
        }
        return true
    }

    /// A device-side install failure that will recur for the SAME build no matter how often we
    /// retry — so we should remember it and stop re-signing+re-pushing. Today: installd's
    /// `DeviceFamilyNotSupported` (e.g. an iPad-only build on an iPhone).
    static func isPermanentDeviceFailure(_ error: Error) -> Bool {
        let s = "\(error)".lowercased()
        return s.contains("devicefamilynotsupported") || s.contains("not built to support this device family")
            // installd rejects a build whose MinimumOSVersion exceeds the device's OS
            // ("DeviceOSVersionTooLow" / "The system version is lower than the minimum OS version").
            // This recurs for the SAME build forever (an old min-iOS-17 build on an iOS-15 phone),
            // so remember it and stop re-signing+re-pushing — otherwise every sweep terminates the
            // running app to attempt an install that can never succeed. A new build (different key,
            // e.g. one rebuilt for a lower deployment target) is retried automatically.
            || s.contains("deviceosversiontoolow")
            || s.contains("system version is lower than the minimum")
    }

    /// Run one install for `t`, but (a) skip a build already known incompatible with this device
    /// and (b) remember a fresh permanent incompatibility so the cascade/daemon don't re-fail it
    /// forever. `buildKey` identifies the exact build (tag/version); a new build retries on its own.
    private static func guardedInstall(_ t: TrackedApp, udid: String, buildKey: String,
                                       log: @escaping (String) -> Void,
                                       _ body: () async throws -> String) async throws -> String {
        if IncompatibleStore.isKnownBad(udid: udid, bundle: t.installedBundleID, buildKey: buildKey) {
            let where_ = t.deviceName.isEmpty ? "this device" : t.deviceName
            let msg = "\(t.name) can’t run on \(where_) (unchanged since it last failed) — skipped until a new build is released."
            log(msg); return msg
        }
        do { return try await body() }
        catch {
            if isPermanentDeviceFailure(error) {
                IncompatibleStore.markBad(udid: udid, bundle: t.installedBundleID, buildKey: buildKey)
                log("\(t.name): not compatible with this device — won’t retry until a new build ships (\(error.localizedDescription))")
            }
            throw error
        }
    }

    public static func refreshOne(_ t: TrackedApp, userInitiated: Bool = false, log: @escaping (String) -> Void,
                                  onProgress: @escaping @Sendable (_ received: Int64, _ total: Int64) -> Void = { _, _ in },
                                  onInstall: @escaping @Sendable (_ percent: Int, _ phase: String) -> Void = { _, _ in }) async throws -> String {
        if Tracked.isSignedOut(t) { throw SideErr.fail(Tracked.signedOutReason(t)) }
        guard let (account, session) = await ensureSession(t.appleID, userInitiated: userInitiated, log: log) else {
            if let why = Anisette.lastFailure { throw SideErr.fail(why) }
            throw SideErr.fail("Couldn't sign in to \(t.appleID) automatically. Open SideStep and sign in again — you may just need to enter a texted code.")
        }
        // Pick the build to install + a stable key identifying it (so guardedInstall can skip a
        // build this device already proved it can't run, and retry once the build changes).
        let buildKey: String
        let body: () async throws -> String
        if !t.githubRepo.isEmpty {
            // GitHub-tracked: the latest release IS the build. If GitHub is unreachable, FAIL —
            // do NOT silently fall through to the old pinned `origin` URL, which reinstalled a
            // stale version and reported success (the "update never gets the newest release" bug).
            guard let rel = await GitHub.latestIPA(repo: t.githubRepo) else {
                throw SideErr.fail("Couldn't reach GitHub to check \(t.githubRepo) for the latest release — will retry.")
            }
            if rel.tag != t.githubTag { log("GitHub: \(t.githubRepo) → \(rel.tag) (was \(t.githubTag.isEmpty ? "none" : t.githubTag))") }
            buildKey = "gh:\(t.githubRepo)@\(rel.tag)"
            body = {
                let ipa = try await GitHub.downloadIPA(rel, onProgress: onProgress)
                defer { try? FileManager.default.removeItem(atPath: ipa) }
                return try await installFromIPA(account: account, session: session, filePath: ipa,
                                                iPadUDID: t.udid, github: (t.githubRepo, rel.tag), log: log, onInstall: onInstall)
            }
        } else if t.origin.hasPrefix("http") {
            // AltStore/http source → re-download the current build from the source each time.
            buildKey = "src:\(t.origin)"
            body = {
                let work = FileManager.default.temporaryDirectory.appendingPathComponent("isl-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let appPath = try await downloadAndUnzipApp(t.origin, into: work, log: log, onProgress: onProgress)
                return try await install(account: account, session: session, appPath: appPath.path, source: t.origin, iPadUDID: t.udid, log: log, onInstall: onInstall)
            }
        } else {
            // Local .ipa/.app → re-sign the cached copy (one-time content, just kept alive).
            buildKey = "file:\(t.source)"
            body = { try await installFromIPA(account: account, session: session, filePath: t.source, iPadUDID: t.udid, log: log, onInstall: onInstall) }
        }
        return try await guardedInstall(t, udid: t.udid, buildKey: buildKey, log: log, body)
    }

    /// Daily sweep: for every GitHub-sourced tracked app whose repo now has a newer
    /// release tag, re-install the latest build (if its device is reachable). The
    /// 7-day refresh handles signing expiry; this handles NEW app versions, so each
    /// app tracks its repo's latest GitHub release.
    public static func checkGitHubUpdates(log: @escaping (String) -> Void) async {
        let apps = Tracked.refreshable().filter { !$0.githubRepo.isEmpty }
        guard !apps.isEmpty else { return }
        let reachable = Set(connectedDevices().map { $0.udid })
        for t in apps {
            guard let rel = await GitHub.latestIPA(repo: t.githubRepo) else { continue }
            guard rel.tag != t.githubTag else { continue }
            guard reachable.contains(t.udid) else {
                log("GitHub: \(t.githubRepo) has \(rel.tag) but \(t.deviceName.isEmpty ? t.udid : t.deviceName) isn't reachable — will retry"); continue
            }
            do { let r = try await refreshOne(t, log: log); log("GitHub update → \(r)") }
            catch { log("GitHub update failed for \(t.githubRepo): \(error)") }
        }
    }

    /// Is version string `a` newer than `b`? Compared component-wise as integers
    /// with MISSING TRAILING COMPONENTS TREATED AS ZERO, so "1.1" and "1.1.0" are
    /// EQUAL (not a < b) — important because the catalog derives versions from git
    /// tags ("v1.1.0" → "1.1.0") while the app's CFBundleShortVersionString may be
    /// "1.1"; a naive .numeric compare would see 1.1.0 > 1.1 and reinstall forever.
    /// A non-empty version is always newer than an unknown (empty) one.
    public static func isNewerVersion(_ a: String, than b: String) -> Bool {
        let a = a.trimmingCharacters(in: .whitespaces), b = b.trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty else { return false }
        guard !b.isEmpty else { return true }
        func parts(_ v: String) -> [Int] {
            v.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
        }
        let pa = parts(a), pb = parts(b)
        for i in 0..<max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false   // all components equal → not newer
    }

    /// Daily sweep companion to `checkGitHubUpdates`, for apps installed from an
    /// AltStore/http CATALOG (not a GitHub repo). A catalog install pins `origin`
    /// to the version-specific downloadURL, so on its own it never moves forward —
    /// this re-resolves each such app in the live catalog by bundle id, and if the
    /// catalog now advertises a newer `version`, reinstalls from the catalog's
    /// CURRENT downloadURL (updating the tracked origin + version).
    /// Refresh ONLY the "latest available version" for an app, straight from its source — the
    /// GitHub release tag or the AltStore catalog — with NO device involved. Records it in
    /// LatestVersionStore so the UI reflects the newest build even when every device is offline.
    /// Returns the version (leading "v" stripped), or nil if the source couldn't be reached.
    @discardableResult
    public static func refreshLatestVersion(for t: TrackedApp, log: @escaping (String) -> Void = { _ in }) async -> String? {
        var version: String? = nil
        if !t.githubRepo.isEmpty {
            if let rel = await GitHub.latestIPA(repo: t.githubRepo) {
                version = rel.tag.hasPrefix("v") ? String(rel.tag.dropFirst()) : rel.tag
            } else {
                log("\(t.name): couldn't reach GitHub (\(t.githubRepo)) to check the latest version.")
            }
        } else {
            // AltStore/catalog app (or a pinned URL whose bundle id the catalog also lists).
            let catalog = await AltStoreCatalog.allApps(force: true)
            if let app = catalog.first(where: { $0.bundleIdentifier == t.origBundleID }), let v = app.version, !v.isEmpty {
                version = v
            } else {
                log("\(t.name): not in the catalog and no GitHub repo — can't check the latest version.")
            }
        }
        if let v = version, !v.isEmpty {
            LatestVersionStore.set(v, forOrigBundle: t.origBundleID)
            log("\(t.name): latest available is \(v).")
        }
        return version
    }

    public static func checkCatalogUpdates(log: @escaping (String) -> Void) async {
        let apps = Tracked.refreshable().filter { $0.githubRepo.isEmpty && $0.origin.hasPrefix("http") }
        guard !apps.isEmpty else { return }
        let catalog = await AltStoreCatalog.allApps(force: true)   // bypass the 10-min cache
        guard !catalog.isEmpty else { return }
        let reachable = Set(connectedDevices().map { $0.udid })
        for t in apps {
            guard let app = catalog.first(where: { $0.bundleIdentifier == t.origBundleID }),
                  let latest = app.version, !app.downloadURL.isEmpty else { continue }
            guard isNewerVersion(latest, than: t.version) else { continue }
            guard reachable.contains(t.udid) else {
                log("Catalog: \(app.name) has \(latest) but \(t.deviceName.isEmpty ? t.udid : t.deviceName) isn't reachable — will retry"); continue
            }
            log("Catalog: \(app.name) → \(latest) (was \(t.version.isEmpty ? "unknown" : t.version))")
            var updated = t
            updated.origin = app.downloadURL          // point refreshOne at the CURRENT build
            do { let r = try await refreshOne(updated, log: log); log("Catalog update → \(r)") }
            catch { log("Catalog update failed for \(app.name): \(error)") }
        }
    }

    /// Uninstall from the device, delete its App ID (frees a free-account slot), untrack.
    public static func removeApp(_ t: TrackedApp, log: @escaping (String) -> Void) async {
        let out = (try? run(helperPath(), ["uninstall", t.udid, t.installedBundleID])) ?? ""
        log("uninstall: \(out.split(separator: "\n").last.map(String.init) ?? out)")
        if let (account, session) = AccountStore.session(for: t.appleID),
           let teams: [ALTTeam] = try? await cont({ ALTAppleAPI.sharedAPI.fetchTeams(for: account, session: session, completionHandler: $0) }),
           let team = resolveTeam(for: account, from: teams),
           let appIDs = try? await ALTAppleAPI.sharedAPI.fetchAppIDs(for: team, session: session),
           let appID = appIDs.first(where: { $0.identifier == t.appIDIdentifier || $0.bundleIdentifier == t.installedBundleID }) {
            _ = try? await withCheckedThrowingContinuation { (c: CheckedContinuation<Bool, Error>) in
                ALTAppleAPI.sharedAPI.deleteAppID(appID, for: team, session: session) { ok, e in ok ? c.resume(returning: true) : c.resume(throwing: e ?? SideErr.fail("deleteAppID")) }
            }
            log("freed the App ID slot")
        }
        Tracked.remove(installedBundleID: t.installedBundleID, udid: t.udid)
        try? FileManager.default.removeItem(atPath: SideStepSupportDir + "/apps/\(sanitize(t.installedBundleID)).app")
    }

    /// Stop tracking an app without touching the device: it stays installed until it expires or
    /// the user deletes it. The cached .app is shared by every device that has the same bundle,
    /// so it goes only with the last record that uses it.
    public static func forgetApp(_ t: TrackedApp, appsDir: String? = nil) {
        Tracked.remove(installedBundleID: t.installedBundleID, udid: t.udid)
        guard !Tracked.all().contains(where: { $0.installedBundleID == t.installedBundleID }) else { return }
        try? FileManager.default.removeItem(atPath: (appsDir ?? SideStepSupportDir + "/apps") + "/\(sanitize(t.installedBundleID)).app")
    }

    /// Uninstall an app whose account is signed out. Unlike removeApp there is no session to free
    /// its App ID with, and the record is kept if the uninstall fails, so the user can try again.
    public static func uninstallSignedOutApp(_ t: TrackedApp, log: @escaping (String) -> Void) async throws {
        guard connectedDevices().contains(where: { $0.udid == t.udid }) else {
            throw SideErr.fail("\(t.deviceName.isEmpty ? "The device" : t.deviceName) isn’t connected. Connect and unlock it, then try again.")
        }
        let out = try run(helperPath(), ["uninstall", t.udid, t.installedBundleID])
        log("uninstall: \(out.split(separator: "\n").last.map(String.init) ?? out)")
        forgetApp(t)
    }

    // MARK: refresh (7-day)

    /// Re-provision + re-sign + reinstall every tracked app, grouped by the account that
    /// installed it and targeting the device it was installed to. Falls back to a silent
    /// re-auth with the keychain-stored password if an account's session has expired.
    public static func refreshAll(log: @escaping (String) -> Void) async throws {
        let tracked = Tracked.refreshable()   // not the apps of signed-out accounts
        guard !tracked.isEmpty else { log("nothing to refresh"); return }

        // single-flight lock (timer + connect-trigger can both fire). The lock holds its owner's PID:
        // a lock left by a process that's gone (SideStep quit mid-refresh) is stale at once, instead
        // of blocking refreshes for 15 minutes. Any lock older than 15 min is stale too.
        let fm = FileManager.default
        let lock = SideStepSupportDir + "/refresh.lock"
        if let attrs = try? fm.attributesOfItem(atPath: lock), let mt = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(mt) < 900 {
            let owner = (try? String(contentsOfFile: lock, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if let owner, owner > 0, kill(owner, 0) != 0, errno == ESRCH {
                log("stale refresh lock from pid \(owner) (no longer running) — taking it over")
            } else {
                log("another refresh is running — skipping"); return
            }
        }
        try? fm.createDirectory(atPath: SideStepSupportDir, withIntermediateDirectories: true)
        fm.createFile(atPath: lock, contents: Data("\(getpid())".utf8))
        defer { try? fm.removeItem(atPath: lock) }

        let now = Date().timeIntervalSince1970
        let connected = Set(connectedDevices().map { $0.udid })
        let fallbackUDID = connectedDevices().first?.udid ?? ""

        var byAccount: [String: [TrackedApp]] = [:]
        for t in tracked {
            let aid = t.appleID.isEmpty ? (AccountStore.appleIDs.first ?? "") : t.appleID
            byAccount[aid, default: []].append(t)
        }

        for (appleID, apps) in byAccount {
            // While automatic sign-in is paused the saved session is known to be dead: don't
            // fetch anisette or check the session with Apple on every refresh tick.
            if case let .blocked(why) = ReauthGate.check(appleID) {
                log("\(appleID): not signing in automatically — \(why); skipping its \(apps.count) app(s)")
                continue
            }
            guard var pair = AccountStore.session(for: appleID) else { log("\(appleID): \(AccountStore.sessionFailureReason(for: appleID)) — skipping"); continue }
            // validate session; re-auth via keychain if needed
            do { _ = try await cont { ALTAppleAPI.sharedAPI.fetchTeams(for: pair.0, session: pair.1, completionHandler: $0) } }
            catch {
                log("session for \(appleID) expired")
                // Without a working session every re-sign below would fail anyway (and hit
                // Apple's developer services once per app), so skip this account's apps.
                guard let r = await unattendedReauth(appleID, log: log) else {
                    log("\(appleID): skipping its \(apps.count) app(s) until sign-in works")
                    continue
                }
                pair = r
            }
            for t in apps {
                // re-sign only once past 70% of the signing window (2 days left on a 7-day free profile)
                if let li = t.lastInstalled, now - li < 0.7 * Double(t.validityDays) * 86400 { log("\(t.name) still fresh — skipping"); continue }
                // Reinstall on the app's OWN device. If that device isn't connected, SKIP —
                // never retarget to whatever other device happens to be plugged in. That
                // fallback silently spread every tracked app onto every same-Apple-ID device
                // (install → Tracked.upsert then bound it there permanently). The fallback is
                // only for LEGACY records that never recorded a device (empty udid).
                let udid: String
                if !t.udid.isEmpty {
                    guard connected.contains(t.udid) else {
                        log("\(t.name): its device isn't connected — skipping (won't install on another device)")
                        continue
                    }
                    udid = t.udid
                } else {
                    udid = fallbackUDID
                }
                if udid.isEmpty { log("no device connected for \(t.name) — skipping"); continue }
                do {
                    log("refreshing \(t.name) [\(appleID)]…")
                    let buildKey: String
                    let body: () async throws -> String
                    if !t.githubRepo.isEmpty {
                        // GitHub unreachable → skip (retry next sweep); never fall back to a stale pinned URL.
                        // Cached up to 10 min: the daemon re-checks every repo each sweep and runs
                        // back-to-back when devices flap — without this it exhausts the 60/hr budget.
                        guard let rel = await GitHub.latestIPA(repo: t.githubRepo, maxAge: 600) else { log("\(t.name): couldn't reach GitHub — will retry"); continue }
                        buildKey = "gh:\(t.githubRepo)@\(rel.tag)"
                        body = { let ipa = try await GitHub.downloadIPA(rel); defer { try? FileManager.default.removeItem(atPath: ipa) }
                                 return try await installFromIPA(account: pair.0, session: pair.1, filePath: ipa, iPadUDID: udid, github: (t.githubRepo, rel.tag), log: log) }
                    } else if t.origin.hasPrefix("http") {
                        buildKey = "src:\(t.origin)"
                        body = { let work = FileManager.default.temporaryDirectory.appendingPathComponent("isl-\(UUID().uuidString)")
                                 try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                                 let appPath = try await downloadAndUnzipApp(t.origin, into: work, log: log)
                                 return try await install(account: pair.0, session: pair.1, appPath: appPath.path, source: t.origin, iPadUDID: udid, log: log) }
                    } else {
                        buildKey = "file:\(t.source)"
                        body = { try await installFromIPA(account: pair.0, session: pair.1, filePath: t.source, iPadUDID: udid, log: log) }
                    }
                    _ = try await guardedInstall(t, udid: udid, buildKey: buildKey, log: log, body)
                } catch { log("refresh \(t.name) FAILED: \(error.localizedDescription)") }
            }
        }
    }
}
