import ClaudeBarShared
import DataSources
import Foundation
import Leaderboard
import Quotas

/// Each WSL distro's tools on the HUD (design, *The HUD, Limits and
/// Settings*): the running distros are probed at the HUD's cadence, and each
/// one's last answer is merged after this PC's, so `cbw_hud_reading` keeps
/// its shape. A distro that stops keeps its last numbers, `notRunning`.
@MainActor
public final class WslHud {
    /// What the app keeps for a distro in `app.json`: the switch, once the
    /// person sets it, and the last reading, for while it isn't running.
    public struct Kept: Equatable, Sendable {
        public let on: Bool?
        public let reading: ProbeReading?
        public let answeredAt: Date?
        public init(on: Bool?, reading: ProbeReading?, answeredAt: Date?) {
            self.on = on
            self.reading = reading
            self.answeredAt = answeredAt
        }
    }

    /// A distro read since the start: its last answer, or why the last run failed.
    private struct Read {
        var reading: ProbeReading?
        var answeredAt: Date?
        var failure: String?
    }

    private let probe: any WslProbing
    private let list: @Sendable (_ runningOnly: Bool) async -> [String]?
    private let interval: Duration
    private let now: @Sendable () -> Date
    private let zone: @Sendable () -> TimeZone
    private let keptDays: WslKeptDays
    private let windowsRoots: @Sendable () -> [ProviderRoots]
    private var kept: [String: Kept] = [:]
    private var read: [String: Read] = [:]
    private var probing: Set<String> = []
    /// The last `-l -q`, readable distros only; nil when it failed or before it came.
    private var distros: [String]?
    private var running: Set<String> = []
    private var runningListedAt: Date?
    private var relisting = false
    private var loop: Task<Void, Never>?
    /// Work started and not yet done, for `settled()`.
    private var pending: [UUID: Task<Void, Never>] = [:]

    /// How often each running distro is probed. Each probe is a new process, so
    /// it holds no answer from the last one: this is as long as ClaudeBar keeps
    /// Claude's, whose server refuses for up to an hour when asked more often.
    public static let cadence: Duration = .seconds(900)

    /// The running list is asked again when an answer finds it older than this.
    static let runningListAge: TimeInterval = 30

    /// `zone`, `kept` and `windows`: Windows' zone, the distros' kept days and
    /// this PC's log roots, for what the Leaderboard counts from WSL now
    /// (`json()`), as the uploader counts it.
    public init(probe: any WslProbing = WslProbe(),
                list: @escaping @Sendable (_ runningOnly: Bool) async -> [String]? = WslHud.list,
                interval: Duration = WslHud.cadence, now: @escaping @Sendable () -> Date = Date.init,
                zone: @escaping @Sendable () -> TimeZone = DataSources.timeZone,
                kept: WslKeptDays = WslKeptDays(),
                windows: @escaping @Sendable () -> [ProviderRoots] = WslDays.windowsRoots) {
        self.probe = probe
        self.list = list
        self.interval = interval
        self.now = now
        self.zone = zone
        self.keptDays = kept
        self.windowsRoots = windows
    }

    /// The switches and kept readings; a running distro whose switch is set
    /// on, from off or from never set (Settings shows that one off until a
    /// reading finds a tool), is probed now, not at the next tick.
    public func configure(_ kept: [String: Kept]) {
        let turnedOn = kept.contains { name, entry in entry.on == true && self.kept[name]?.on != true }
        self.kept = kept
        if turnedOn && loop != nil { refresh() }
    }

    /// `app.json`'s `wsl`: `{"<distro>": {"on", "answeredAt", "reading"}}`.
    /// A distro whose reading doesn't decode (from another version) keeps its switch.
    public nonisolated static func kept(fromJSON text: String) -> [String: Kept] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return [:] }
        var kept: [String: Kept] = [:]
        for (distro, value) in object {
            guard let entry = value as? [String: Any] else { continue }
            let reading = entry["reading"].flatMap { reading -> ProbeReading? in
                guard !(reading is NSNull), let data = try? JSONSerialization.data(withJSONObject: reading) else { return nil }
                return try? ProbeReading.decoder().decode(ProbeReading.self, from: data)
            }
            kept[distro] = Kept(on: entry["on"] as? Bool, reading: reading,
                                answeredAt: (entry["answeredAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
        }
        return kept
    }

    /// This PC's answer with each distro's; the first call starts the probes' cadence.
    public func answer(merging windows: HudMonitor.Answer) -> HudMonitor.Answer {
        start()
        if let listedAt = runningListedAt, now().timeIntervalSince(listedAt) > Self.runningListAge, !relisting {
            relisting = true
            track { [list] in
                // A list that failed says nothing about what runs: keep the last one.
                if let found = await list(true) { self.running = Set(found) }
                self.runningListedAt = self.now()
                self.relisting = false
            }
        }
        let shown = (distros ?? []).filter { kept[$0]?.on != false }.map { name in
            let last = read[name]
            return WslDistro(name: name, running: running.contains(name),
                             reading: last?.reading ?? kept[name]?.reading,
                             answeredAt: last?.answeredAt ?? kept[name]?.answeredAt,
                             failure: last?.failure)
        }
        return WslLineup.merge(windows, with: shown)
    }

    /// Probes every running distro that isn't off, now; doesn't wait for them.
    /// The task returned is the lists and the check of what to probe, not the runs.
    @discardableResult
    public func refresh() -> Task<Void, Never> {
        track { await self.refreshNow() }
    }

    /// The reply's `wsl`: `{installed, timeZone, leaderboard, distros: [{name,
    /// running, on, probing, answeredAt, reading, error, sharedLogs, keptZone}]}`.
    /// `timeZone` is the name Windows' zone goes to a distro by, or null;
    /// `leaderboard` what the Leaderboard counts from WSL now, each distro
    /// with the providers that have a day with tokens in the last 30 days;
    /// `sharedLogs` a distro's log roots another distro's kept days read too;
    /// `keptZone` the zone a distro's kept days were counted in when it isn't
    /// `timeZone`, so they're left out, else null (always null with no `timeZone`).
    public func json() throws -> [String: Any] {
        let encoder = ProbeReading.encoder()
        let date = now(), timeZone = zone()
        let zoneName = WslZone.name(for: timeZone, at: date)
        let entries = keptDays.all()
        let counted = WslKeptDays.current(entries, zone: zoneName, windows: windowsRoots())
        let rows = try (distros ?? []).map { name -> [String: Any] in
            let last = read[name]
            let reading = last?.reading ?? kept[name]?.reading
            let answeredAt = last?.answeredAt ?? kept[name]?.answeredAt
            let keptZone = zoneName.flatMap { zone in entries.first { $0.distro == name }.map(\.timeZone).flatMap { $0 == zone ? nil : $0 } }
            return [
                "name": name,
                "running": running.contains(name),
                "on": kept[name]?.on.map { $0 as Any } ?? NSNull(),
                "probing": probing.contains(name),
                "answeredAt": answeredAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
                "reading": try reading.map { try JSONSerialization.jsonObject(with: encoder.encode($0)) } ?? NSNull(),
                "error": last?.failure ?? NSNull(),
                "sharedLogs": try JSONSerialization.jsonObject(with: encoder.encode(counted.shared[name] ?? [])),
                "keptZone": keptZone.map { $0 as Any } ?? NSNull(),
            ]
        }
        return ["installed": distros != nil, "timeZone": zoneName.map { $0 as Any } ?? NSNull(),
                "leaderboard": Self.leaderboard(counted.entries, at: date, in: timeZone), "distros": rows]
    }

    /// Each distro with the providers that have a day with tokens in the 30
    /// days ending today in `zone`, providers and distros sorted; a distro
    /// with none left out.
    static func leaderboard(_ entries: [WslKeptDays.Entry], at date: Date, in zone: TimeZone) -> [[String: Any]] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let window = DateRange.last(30, endingOn: date, calendar: calendar)
        let first = DailyTokens.day(of: window.first, calendar: calendar), last = DailyTokens.day(of: window.last, calendar: calendar)
        return entries.sorted { $0.distro < $1.distro }.compactMap { entry in
            let providers = Set(entry.days.filter { $0.day >= first && $0.day <= last && $0.total > 0 }.map(\.provider)).sorted()
            return providers.isEmpty ? nil : ["distro": entry.distro, "providers": providers]
        }
    }

    /// Waits for every list and run started so far, and any they start.
    func settled() async {
        while let task = pending.values.first { await task.value }
    }

    /// Starts the cadence once: a refresh now, then one every `interval`.
    private func start() {
        guard loop == nil else { return }
        refresh()
        loop = Task { [weak self, interval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                self?.refresh()
            }
        }
    }

    private func refreshNow() async {
        let list = self.list
        async let all = list(false)
        async let up = list(true)
        let (found, foundRunning) = await (all, up)
        distros = found.map(WslCommand.readable)
        // A running list that failed keeps the last one for the HUD, but starts
        // no run: `wsl.exe -d` would start a distro that stopped since.
        if let foundRunning { running = Set(foundRunning) } else if found == nil { running = [] }
        runningListedAt = now()
        guard foundRunning != nil else { return }
        for distro in distros ?? [] where running.contains(distro) && kept[distro]?.on != false && !probing.contains(distro) {
            probing.insert(distro)
            track { [probe] in
                let result = await probe.run(distro: distro, logsOnly: false)
                self.probing.remove(distro)
                var last = self.read[distro] ?? Read(reading: self.kept[distro]?.reading, answeredAt: self.kept[distro]?.answeredAt)
                switch result {
                case .success(let reading):
                    last = Read(reading: reading, answeredAt: self.now(), failure: nil)
                case .failure(let failure):
                    last.failure = failure.message
                }
                self.read[distro] = last
            }
        }
    }

    /// Runs `work` on the main actor, kept in `pending` until it's done.
    @discardableResult
    private func track(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task {
            await work()
            self.pending[id] = nil
        }
        pending[id] = task
        return task
    }

    /// `wsl.exe -l -q`, or `-l --running -q`; nil when WSL isn't there or the list fails.
    public nonisolated static func list(runningOnly: Bool) async -> [String]? {
        await withCheckedContinuation { continuation in
            Thread {
                let output = SystemWslProcesses().run(WslProbe.systemWsl, WslCommand.list(runningOnly: runningOnly),
                                                      timeout: WslProbe.stepTimeout)
                guard let output, output.exit == 0 else { return continuation.resume(returning: nil) }
                continuation.resume(returning: WslCommand.distros(in: output.stdout))
            }.start()
        }
    }

    /// Before an uninstall: `--end all` in each running distro, 20 s in all,
    /// inside the 30 s Velopack gives the uninstall hook. The distros swept,
    /// or -1 when `wsl.exe` couldn't list them.
    public nonisolated static func endAll() -> Int32 {
        endAll(processes: SystemWslProcesses(), wsl: WslProbe.systemWsl, probe: WslProbe.bundled, budget: 20)
    }

    nonisolated static func endAll(processes: any WslProcesses, wsl: URL, probe: URL, budget: TimeInterval) -> Int32 {
        let end = Date().addingTimeInterval(budget)
        func left(atMost seconds: Int) -> Duration? {
            let remaining = end.timeIntervalSinceNow
            return remaining > 0 ? .milliseconds(Int(min(remaining, Double(seconds)) * 1000)) : nil
        }
        guard let first = left(atMost: 5),
              let listed = processes.run(wsl, WslCommand.list(runningOnly: true), timeout: first), listed.exit == 0 else { return -1 }
        let windowsPath = probe.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? probe.path
        var swept: Int32 = 0
        for distro in WslCommand.readable(WslCommand.distros(in: listed.stdout)) {
            guard let step = left(atMost: 5),
                  let path = processes.run(wsl, WslCommand.wslpath(distro: distro, path: windowsPath), timeout: step), path.exit == 0
            else { continue }
            let linux = WslCommand.text(in: path.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let step = left(atMost: 10),
                  let ended = processes.run(wsl, WslCommand.end(distro: distro, probe: linux, target: "all"), timeout: step),
                  ended.exit == 0 else { continue }
            swept += 1
        }
        return swept
    }
}
