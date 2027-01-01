import DataSources
import Foundation
import Leaderboard
import Quotas
import Testing
import WinSDK
@testable import ClaudeBarShared
@testable import ClaudeBarWindows

/// What one run of the hourly upload logs: when it started, how long it took
/// and where the time went, and how it ended, on a clock the test moves.
@Suite @MainActor
struct HourlyUploadTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cbw-hourly-\(UUID().uuidString)", isDirectory: true)
    private let keys = MemoryKeyStore()
    private let clock = HandClock()
    private let lines = Lines()
    private var settingsURL: URL { folder.appendingPathComponent("settings.json") }

    /// A process' client: listing the distros takes 17.2 s, this PC's logs 7.9 s.
    private func client(_ server: AcceptingServer) -> Client {
        let clock = self.clock
        let wsl = WslDays(fresh: true, kept: WslKeptDays(folder: folder.appendingPathComponent("days", isDirectory: true)),
                          list: { _ in clock.advance(.milliseconds(17_200)); return [] },
                          switches: { [:] }, windows: { [] }, log: { _ in })
        let logs = DeviceTokenLogs(windows: SlowLogs { clock.advance(.milliseconds(7_900)) }, providers: [], wsl: wsl,
                                   calendar: DataSources.calendar, clock: { clock.now })
        return Client(api: server, keys: keys, settings: SettingsFile(url: settingsURL, lockName: #"Local\ClaudeBar.test."# + folder.lastPathComponent),
                      logs: logs, machine: SomePC())
    }

    private func join() async throws {
        try await client(AcceptingServer()).membership().join(as: #require(Username("tokenwhale")), sharing: ["claude"])
    }

    /// A run whose client takes 0.5 s to make.
    private func run(_ server: AcceptingServer) async -> Int32 {
        await HourlyUpload(client: { clock.advance(.milliseconds(500)); return client(server) }, clock: { clock.now },
                           log: { level, line in lines.add("\(level) \(line)") }).run()
    }

    @Test func `should log when an upload started, how long each part took, and that it uploaded`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await join()

        let code = await run(AcceptingServer { [clock] in clock.advance(.milliseconds(640)) })

        #expect(code == 0)
        #expect(lines.all == ["info Leaderboard upload started by the scheduled task",
                              "info Leaderboard upload took 26.2 s: WSL 17.2 s, this PC's logs 7.9 s, sending 0.6 s",
                              "info Leaderboard uploaded by the scheduled task"])
    }

    @Test func `should log how long an upload that failed took, before why`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await join()

        let code = await run(AcceptingServer { [clock] in
            clock.advance(.seconds(60))
            throw LeaderboardError.unreachable
        })

        #expect(code == 1)
        #expect(lines.all == ["info Leaderboard upload started by the scheduled task",
                              "info Leaderboard upload took 85.6 s: WSL 17.2 s, this PC's logs 7.9 s, sending 60.0 s",
                              "error Leaderboard upload failed: \(LeaderboardError.unreachable.localizedDescription)"])
    }

    /// Another program holds the settings file, so the upload can't be recorded.
    @Test func `should log how long an upload took that the settings file didn't get`() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await join()
        let path = settingsURL.path, held = Held()
        defer { held.close() }

        let code = await run(AcceptingServer { held.open(path) })

        #expect(code == 2)
        #expect(lines.all.count == 3)
        #expect(lines.all.dropFirst().first == "info Leaderboard upload took 25.6 s: WSL 17.2 s, this PC's logs 7.9 s, sending 0.0 s")
        #expect(lines.all.last?.hasPrefix("error Leaderboard uploaded, but the settings file wasn't updated: ") == true)
    }

    @Test func `should log that a run started and skipped, when this PC hasn't joined`() async {
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(await run(AcceptingServer()) == 0)

        #expect(lines.all == ["info Leaderboard upload started by the scheduled task", "info Leaderboard upload skipped: not joined"])
    }

    /// A copied key uploads nothing, so nothing is read: the whole run only.
    @Test func `should give only the whole time when nothing was read`() {
        let start = clock.now
        #expect(HourlyUpload.took(from: start, to: start + .milliseconds(1_960), read: nil) == "Leaderboard upload took 2.0 s")
    }
}

/// A clock that moves only when told.
private final class HandClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { time } }
    func advance(_ duration: Duration) { lock.withLock { time += duration } }
}

/// Today's `claude` tokens, read while `reading` runs.
@MainActor
private final class SlowLogs: TokenLogs {
    private let reading: () -> Void
    init(reading: @escaping () -> Void) { self.reading = reading }
    var providersWithLogs: Set<String> { ["claude"] }
    func days(in range: DateRange) async -> [LoginDays] {
        reading()
        let calendar = DataSources.calendar()
        return [WslKeptDaysTests.pc(DailyTokens.day(of: Date(), calendar: calendar), 100, calendar)]
    }
}

private struct SomePC: MachineIdentity {
    var hardwareUUID: String? { "4C4C4544-0042-3510-8048-B3C04F4A3133" }
    var model: DeviceLabel { DeviceLabel("Windows PC")! }
}

/// A file held open so that it can't be replaced.
private final class Held: @unchecked Sendable {
    private var handle: HANDLE?
    func open(_ path: String) {
        handle = path.withCString(encodedAs: UTF16.self) {
            CreateFileW($0, DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil, DWORD(OPEN_EXISTING), 0, nil)
        }
    }
    func close() { if let handle { CloseHandle(handle) } }
}
