import DataSources
import Foundation
import Monitoring
import Providers
import Quotas

/// The HUD's limits on this PC: ClaudeBar's own `QuotaMonitor` over every
/// provider ClaudeBar finds here, made as the Mac makes them (the bundled
/// definitions and the person's own, on one `Engine`), with the person's
/// settings as ClaudeBar keeps them (`ClaudeBarSettings`).
///
/// The first answer starts its background refresh; every answer is read
/// from the snapshots the monitor holds then, so the HUD never waits on a
/// tool. *Refresh* refreshes every login first.
@MainActor
public final class HudMonitor {
    /// A login in the lineup the HUD has no fresh numbers for, and why:
    /// `reading` (not read yet), `notSetUp` (no tool or sign-in on this PC),
    /// `signedOut`, or `failed` (its last refresh failed; any numbers it
    /// showed before stay in the reading). A WSL distro's tool can also be
    /// `notRunning` (the distro is stopped; its numbers are the last read,
    /// `WslLineup`). `message` is the text a person reads: what setting it
    /// up takes, or what failed.
    public struct Problem: Equatable, Sendable, Codable {
        public let id: String
        public let kind: String
        public let message: String
    }

    /// How the app draws a login: the name the lineup prints and its
    /// product's colour in a light and a dark theme (`#RRGGBB`). A group
    /// (`omp/Codex`) is drawn as the product it names. `place` is where the
    /// login is read when it isn't this PC (`WSL`, `WSL Ubuntu-26.04`), which
    /// its name already ends with, so the app says it once where it puts two
    /// names together (`Claude · work · WSL · via Oh My Pi`).
    public struct Look: Equatable, Sendable, Codable {
        public let id: String
        public let name: String
        public let light: String
        public let dark: String
        public let place: String?

        public init(id: String, name: String, light: String, dark: String, place: String? = nil) {
            self.id = id
            self.name = name
            self.light = light
            self.dark = dark
            self.place = place
        }
    }

    public struct Answer: Equatable, Sendable, Codable {
        public let reading: HudReading
        /// When the newest numbers in the reading were read.
        public let readAt: Date?
        public let problems: [Problem]
        /// One for each login in the reading or the problems, in lineup order.
        public let looks: [Look]

        /// `{reading, readAt, problems, looks}`, every date in seconds since 1970.
        public func json() throws -> [String: Any] {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            func object(_ value: some Encodable) throws -> Any {
                try JSONSerialization.jsonObject(with: encoder.encode(value), options: [.fragmentsAllowed])
            }
            return ["reading": try object(reading), "readAt": readAt.map { $0.timeIntervalSince1970 } ?? NSNull(),
                    "problems": try object(problems), "looks": try object(looks)]
        }
    }

    public let monitor: QuotaMonitor
    private let clock: any Clock
    private let interval: Duration
    /// Every provider ClaudeBar knows, for the colours of the products an aggregator's groups name.
    private let definitions: [ProviderDefinition]
    /// Each login's background refresh, once started.
    private var loops: [Task<Void, Never>] = []
    /// Logins found with no tool or sign-in to read with, at the last refresh.
    private var notReady: Set<String> = []

    /// `interval` is the background cadence, ClaudeBar's default 10 minutes
    /// unless given; a login whose data source keeps its answer longer waits
    /// that long.
    public init(monitor: QuotaMonitor, clock: any Clock = SystemClock(), interval: Duration = .seconds(600),
                definitions: [ProviderDefinition] = Array(ProviderFactory.builtInDefinitions.values)) {
        self.monitor = monitor
        self.clock = clock
        self.interval = interval
        self.definitions = definitions
    }

    /// Every provider ClaudeBar finds on this PC, on this PC's platform.
    public convenience init(settings: ClaudeBarSettings = ClaudeBarSettings()) {
        let engine = Engine(settings: settings)
        let definitions = ProviderCatalog().detect().map { Self.fallingBackToCloud($0, settings: settings) }
        let providers = Providers(ProviderFactory.make(definitions, engine: engine), settings: settings,
                                  make: { ProviderFactory.make($0, engine: engine) })
        self.init(monitor: QuotaMonitor(providers: providers, clock: SystemClock(), settingsRepository: settings,
                                        statusPolicy: { settings.statusPolicy() }),
                  definitions: definitions)
    }

    /// What the HUD shows now. The first call starts the background refresh.
    public func answer() -> Answer {
        start()
        return current()
    }

    /// Refreshes every login in the lineup now, then answers.
    public func refresh() async -> Answer {
        start()
        await monitor.refreshAll()
        for login in monitor.lineup { await checkReadiness(of: login) }
        return current()
    }

    /// Starts each login's background refresh, once. Every login has its own
    /// wait: one `QuotaMonitor` loop over the lineup would wait for the
    /// slowest of them, whether or not that one is set up here (CodeBuddy's
    /// 30 minutes, Claude's 15).
    private func start() {
        guard loops.isEmpty else { return }
        loops = monitor.lineup.map { login in
            Task { [weak self, clock] in
                while !Task.isCancelled {
                    guard let wait = await self?.refreshInBackground(login) else { return }
                    do { try await clock.sleep(for: wait) } catch { return }
                }
            }
        }
    }

    /// Refreshes `login` as the monitor's own loop does, then answers how
    /// long until the next: `interval`, or as long as its data source keeps an
    /// answer, asked each time so a data source picked since counts.
    private func refreshInBackground(_ login: Account) async -> Duration {
        await FetchContext.$qualityOfService.withValue(.utility) {
            await monitor.refresh(providerId: login.id, kind: .background)
        }
        await checkReadiness(of: login)
        return max(interval, monitor.product(of: login)?.backgroundRefreshFloor ?? .zero)
    }

    /// Whether a login without an error has nothing to read with: the monitor
    /// skips it without a word, as ClaudeBar's popover does, and keeps any
    /// numbers it showed before.
    private func checkReadiness(of login: Account) async {
        if login.lastError == nil, let product = monitor.product(of: login), await !product.isAvailable(login) {
            notReady.insert(login.id)
        } else {
            notReady.remove(login.id)
        }
    }

    /// Antigravity's App source with the Cloud source after it, as ClaudeBar
    /// read it until v0.5.31. Since then ClaudeBar reads only the source picked
    /// in its settings, and App can't read Antigravity 2.36 and later; this
    /// app has no such setting, so without a pick it still tries both. A pick
    /// made by hand in ClaudeBar's settings file counts from the next start.
    static func fallingBackToCloud(_ definition: ProviderDefinition, settings: any MultiAccountSettingsRepository) -> ProviderDefinition {
        guard definition.id == "antigravity", settings.dataSourceKind(forProvider: definition.id) == nil,
              definition.dataSource("cloud") != nil,
              var json = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(definition))) as? [String: Any],
              var sources = json["dataSources"] as? [[String: Any]],
              let app = sources.firstIndex(where: { $0["kind"] as? String == "local" }) else { return definition }
        sources[app]["fallback"] = "cloud"
        sources[app]["fallbackOn"] = ["cliNotFound": "cloud"]
        json["dataSources"] = sources
        let data = try? JSONSerialization.data(withJSONObject: json)
        return data.flatMap { try? ProviderDefinition.parse($0, origin: definition.profile.origin) } ?? definition
    }

    private func current() -> Answer {
        let lineup = monitor.lineup
        // Each login under its lineup id, so two logins of one product are two tools.
        let snapshots = lineup.compactMap { login in monitor.usage(of: login).map { Self.renamed($0, to: login.id) } }
        let reading = HudReading(snapshots: snapshots, policy: monitor.statusPolicy)
        let problems = lineup.compactMap(problem(of:))
        let shown = Set(snapshots.map(\.providerId) + problems.map(\.id))
        let looks = lineup.filter { shown.contains($0.id) }.map { login in
            Look(id: login.id, name: monitor.lineupName(of: login),
                 light: ProviderTokenLogs.hex(login.look.color?.light), dark: ProviderTokenLogs.hex(login.look.color?.dark))
        }
        return Answer(reading: reading, readAt: snapshots.map(\.capturedAt).max(),
                      problems: Self.spread(problems, over: reading),
                      looks: Self.looks(looks, for: reading, definitions: definitions))
    }

    private func problem(of login: Account) -> Problem? {
        // What setting it up takes; a definition that says nothing has its title, *Set up <name>*.
        let setup = {
            let notice = self.monitor.setupNotice(of: login)
            return notice.text.isEmpty ? notice.title : notice.text
        }
        if let error = login.lastError {
            switch error as? UsageError {
            // Not set up is left out of the HUD; a CLI gone while its numbers stay makes them stale, a failure.
            case .cliNotFound? where monitor.usage(of: login) == nil: return Problem(id: login.id, kind: "notSetUp", message: setup())
            case .authenticationRequired?, .sessionExpired?: return Problem(id: login.id, kind: "signedOut", message: setup())
            default:
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                return Problem(id: login.id, kind: "failed", message: message)
            }
        }
        if notReady.contains(login.id) {
            // As with a CLI gone: nothing to read with, so numbers it still has are stale.
            return Problem(id: login.id, kind: monitor.usage(of: login) == nil ? "notSetUp" : "failed", message: setup())
        }
        guard monitor.usage(of: login) == nil else { return nil }
        return Problem(id: login.id, kind: "reading", message: "")
    }

    /// A login's usage under its lineup id (`codex.work`), with the plan and
    /// the notes its card shows beside the limits.
    static func renamed(_ snapshot: UsageSnapshot, to id: String) -> UsageSnapshot {
        UsageSnapshot(providerId: id, quotas: snapshot.quotas, capturedAt: snapshot.capturedAt,
                      accountTier: snapshot.accountTier, extensionMetrics: snapshot.extensionMetrics)
    }

    /// The lineup's looks, each login's groups after it: a group in the
    /// colours of the product whose name it starts with (`Codex`, `Claude ·
    /// work`), or the login's own when ClaudeBar knows no such product, and
    /// named as its section with a long account shortened: past 8 characters,
    /// 7 and "…".
    static func looks(_ lineup: [Look], for reading: HudReading, definitions: [ProviderDefinition]) -> [Look] {
        lineup.flatMap { login in
            [login] + reading.tools.filter { $0.via == login.id }.compactMap { tool -> Look? in
                guard let group = tool.group else { return nil }
                var parts = group.components(separatedBy: " · ")
                let product = definitions.first { $0.profile.name == parts[0] && $0.profile.look.color != nil }?.profile.look.color
                parts = [parts[0]] + parts.dropFirst().map { $0.count > 8 ? String($0.prefix(7)) + "…" : $0 }
                return Look(id: tool.id, name: parts.joined(separator: " · "),
                            light: product.map { ProviderTokenLogs.hex($0.light) } ?? login.light,
                            dark: product.map { ProviderTokenLogs.hex($0.dark) } ?? login.dark)
            }
        }
    }

    /// A login's problem is each of its groups' while it has their numbers:
    /// they were read together, so they're stale together. A group of notes
    /// alone has no numbers to stale, and keeps what its notes say.
    static func spread(_ problems: [Problem], over reading: HudReading) -> [Problem] {
        problems.flatMap { problem in
            let tools = reading.tools.filter { ($0.id == problem.id || $0.via == problem.id) && !$0.notesOnly }
            return tools.isEmpty ? [problem] : tools.map { Problem(id: $0.id, kind: problem.kind, message: problem.message) }
        }
    }
}
