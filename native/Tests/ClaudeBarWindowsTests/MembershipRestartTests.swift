import Foundation
import Leaderboard
import Quotas
import Testing
@testable import ClaudeBarShared
@testable import ClaudeBarWindows

/// What a restart, or the hourly uploader's own process, finds: the
/// membership the app joined, from the settings file and the key store alone.
@MainActor
@Suite
struct MembershipRestartTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cbw-\(UUID().uuidString)", isDirectory: true)
    private let keys = MemoryKeyStore()
    private let server = AcceptingServer()

    private var settingsURL: URL { folder.appendingPathComponent("settings.json") }
    private var lockName: String { #"Local\ClaudeBar.test."# + folder.lastPathComponent }

    /// A client as a new process builds it: nothing in memory but the file and
    /// the key, and token logs read from the test's folder, not the person's,
    /// with the distros' kept days from it too.
    private func process(on machine: String = "4C4C4544-0042-3510-8048-B3C04F4A3133") -> Client {
        Client(api: server, keys: keys, settings: SettingsFile(url: settingsURL, lockName: lockName),
               logs: DeviceTokenLogs(windows: ProviderTokenLogs(home: folder.appendingPathComponent("home", isDirectory: true)),
                                     wsl: WslDays(kept: WslKeptDays(folder: folder.appendingPathComponent("days", isDirectory: true)),
                                                  windows: { [] })),
               machine: FixedMachine(hardwareUUID: machine))
    }

    @Test func `should still be the member it joined as, sharing the same providers, after a restart`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = process().membership()
        try await app.join(as: #require(Username("tokenwhale")), sharing: ["omp"])

        let restarted = process().membership()

        #expect(restarted.isJoined)
        #expect(restarted.username?.value == "tokenwhale")
        #expect(restarted.sharing == ["omp"])
    }

    /// The settings file and the key copied to another PC, as a cloned disk or
    /// virtual machine brings them (design §2a): the PC that joined still
    /// uploads after a restart, and the other notices the copy and uploads nothing.
    @Test func `should notice the key on another PC after a restart, and not on the one that joined`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await process(on: "PC-A").membership().join(as: #require(Username("tokenwhale")), sharing: ["omp"])

        let same = process(on: "PC-A"), other = process(on: "PC-B")
        let sameUpload = same.uploader(for: same.membership()), otherUpload = other.uploader(for: other.membership())
        await sameUpload.uploadNow()
        await otherUpload.uploadNow()

        #expect(sameUpload.lastError == nil)
        #expect(otherUpload.lastError == .keyCopied)
    }

    /// *Keep the key here* on the other PC holds across its restarts.
    @Test func `should keep the key on the other PC after a restart, once the person keeps it there`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await process(on: "PC-A").membership().join(as: #require(Username("tokenwhale")), sharing: ["omp"])

        try process(on: "PC-B").membership().keepKeyHere()

        let restarted = process(on: "PC-B")
        let upload = restarted.uploader(for: restarted.membership())
        await upload.uploadNow()
        #expect(upload.lastError == nil)
    }

    /// The uploader runs in a process of its own: it uploads as the member,
    /// and the app, reading afresh, sees when.
    @Test func `should upload from the uploader's own process, and the app see the upload after it`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await process().membership().join(as: #require(Username("tokenwhale")), sharing: ["omp"])

        let uploaderProcess = process()
        let uploader = uploaderProcess.uploader(for: uploaderProcess.membership())
        await uploader.uploadNow()

        #expect(uploader.lastError == nil)
        #expect(process().membership().lastUpload != nil)
    }

    @Test func `should forget the membership and the key on leaving, for every process after`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await process().membership().join(as: #require(Username("tokenwhale")), sharing: ["omp"])

        try await process().membership().leave()

        #expect(!process().membership().isJoined)
        #expect(keys.load() == nil)
    }

    /// The hourly uploader read the membership before the person stopped
    /// sharing a provider in the app; the upload, ending after, records only
    /// that it uploaded.
    @Test func `should keep a provider the app stopped sharing while an upload was running, and record the upload`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await process().membership().join(as: #require(Username("tokenwhale")), sharing: ["omp", "claude"])
        let uploaderProcess = process()
        let uploader = uploaderProcess.uploader(for: uploaderProcess.membership())

        process().membership().stopSharing("omp")
        await uploader.uploadNow()

        let after = process().membership()
        #expect(after.sharing == ["claude"])
        #expect(after.lastUpload != nil)
    }

    @Test func `should not bring back a membership that left while an upload was running`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await process().membership().join(as: #require(Username("tokenwhale")), sharing: ["omp"])
        let uploaderProcess = process()
        let uploader = uploaderProcess.uploader(for: uploaderProcess.membership())

        try await process().membership().leave()
        await uploader.uploadNow()

        #expect(SettingsFile(url: settingsURL, lockName: lockName).leaderboardRecord() == nil)
    }
}

private struct FixedMachine: MachineIdentity {
    let hardwareUUID: String?
    var model: DeviceLabel { DeviceLabel("Windows PC")! }
}

final class MemoryKeyStore: SigningKeyStore, @unchecked Sendable {
    private var stored: Data?
    func load() -> Data? { stored }
    func save(_ rawKey: Data) { stored = rawKey }
    func delete() { stored = nil }
}

/// A server that takes every call; `onUpload` runs in each upload, and may refuse it.
final class AcceptingServer: LeaderboardAPI, @unchecked Sendable {
    private let onUpload: @Sendable () throws -> Void

    init(onUpload: @escaping @Sendable () throws -> Void = {}) {
        self.onUpload = onUpload
    }

    func join(username: String, publicKey: String, label: String) async throws {}
    func upload(_ days: [DailyTokens], as credentials: MemberCredentials) async throws -> [RefusedDay] {
        try onUpload()
        return []
    }
    func me(period: BoardPeriod, provider: String?, as credentials: MemberCredentials) async throws -> MemberSummary {
        MemberSummary(onBoard: nil, days: [], visible: true)
    }
    func export(as credentials: MemberCredentials) async throws -> Data { Data("{}".utf8) }
    func update(_ change: MemberChange, as credentials: MemberCredentials) async throws {}
    func leave(as credentials: MemberCredentials) async throws {}
    func board(period: BoardPeriod, provider: String?) async throws -> [Board.Member] { [] }
    func globe(period: BoardPeriod) async throws -> GlobeSummary { GlobeSummary(countries: [], present: []) }
    func requestDevice(publicKey: String, label: String) async throws -> DeviceAuthorization { throw LeaderboardError.unreachable }
    func approval(of key: SigningKey) async throws -> DeviceApproval { .waiting }
    func pendingDevice(code: DeviceCode, as credentials: MemberCredentials) async throws -> PendingDevice { throw LeaderboardError.unknownCode }
    func approveDevice(code: DeviceCode, as credentials: MemberCredentials) async throws -> Device { throw LeaderboardError.unknownCode }
    func removeDevice(_ publicKey: String, as credentials: MemberCredentials) async throws {}
    func deleteDays(of publicKey: String, provider: String?, day: String?, as credentials: MemberCredentials) async throws {}
}
