import Diagnostics
import Foundation

/// One run of `claudebar-upload.exe`, which Task Scheduler starts every hour:
/// it uploads, and the log says when it started, how long it took and where
/// the time went, and how it ended, that line last.
@MainActor
public struct HourlyUpload {
    public enum Level: Sendable { case info, error }

    private let client: () -> Client
    private let clock: () -> ContinuousClock.Instant
    private let log: (Level, String) -> Void

    /// `client` is made once the run has started, so its time counts too.
    /// `clock` never goes back, whatever happens to the PC's date and time.
    public init(client: @escaping () -> Client, clock: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
                log: @escaping (Level, String) -> Void = HourlyUpload.log) {
        self.client = client
        self.clock = clock
        self.log = log
    }

    /// Uploads, and answers the code the process ends with.
    public func run() async -> Int32 {
        let started = clock()
        log(.info, "Leaderboard upload started by the scheduled task")
        let client = self.client()
        let membership = client.membership()
        guard membership.isOn, membership.isJoined else {
            log(.info, "Leaderboard upload skipped: \(membership.isOn ? "not joined" : "turned off")")
            return 0
        }
        let uploader = client.uploader(for: membership)
        await uploader.uploadNow()
        log(.info, Self.took(from: started, to: clock(), read: client.logs.lastRead))
        if let error = uploader.lastError {
            log(.error, "Leaderboard upload failed: \(error.localizedDescription)")
            return 1
        }
        if let failure = client.settings.takeFailure() {
            // Uploaded, but not recorded here: the next run sends the same days again, which replace themselves.
            log(.error, "Leaderboard uploaded, but the settings file wasn't updated: \(failure)")
            return 2
        }
        log(.info, "Leaderboard uploaded by the scheduled task")
        return 0
    }

    public nonisolated static func log(_ level: Level, _ line: String) {
        switch level {
        case .info: AppLog.network.info(line)
        case .error: AppLog.network.error(line)
        }
    }

    /// The whole run, and in it the two reads and what came after them: the
    /// request, and recording its answer. A run that read nothing has no parts.
    static func took(from started: ContinuousClock.Instant, to ended: ContinuousClock.Instant, read: DeviceTokenLogs.Read?) -> String {
        let whole = "Leaderboard upload took \(seconds(ended - started))"
        guard let read else { return whole }
        return whole + ": WSL \(seconds(read.wsl)), this PC's logs \(seconds(read.windows)), sending \(seconds(ended - read.ended))"
    }

    /// `25.7 s`, to the nearest tenth.
    private static func seconds(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        let tenths = seconds * 10 + (attoseconds + 50_000_000_000_000_000) / 100_000_000_000_000_000
        return "\(tenths / 10).\(tenths % 10) s"
    }
}
