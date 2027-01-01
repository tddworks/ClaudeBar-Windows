import Foundation
import Quotas

/// What the HUD shows (docs/plans/2026-10-13-hud-design.md): for each signed-in
/// tool, a line per limit, read through ClaudeBar's own rules (status under
/// the person's policy, pace, the expected-pace tick), so a limit reads the
/// same on Windows as in the Mac's popover. Numbers and dates, not words:
/// the app formats them in the person's language.
///
/// A tool whose limits carry a `group` (an aggregator such as Oh My Pi,
/// reading Claude, Codex and Kimi accounts) is a tool per group, as the
/// Mac's popover gives each group its own section.
///
/// Beside the limits, what the Mac's card shows too: each section's notes
/// (`UsageSnapshot.extensionMetrics`, a group's under that group, as
/// `quotaGroups` puts them), the login's plan badge, and whether a note says
/// omp signed the account out. A group with notes and no limit (an account
/// omp measures nothing for, or signed out) is a tool too, after those with
/// limits, as the Mac puts its note-only sections last.
public struct HudReading: Equatable, Sendable, Codable {
    public struct Line: Equatable, Sendable, Codable {
        /// ClaudeBar's own persisted key for the limit (`QuotaType.quotaKey`:
        /// `session`, `time:Claude 5h · work`): the same from one reading to
        /// the next, whatever its title, and naming the account where an
        /// aggregator reads several.
        public let key: String
        /// The window's short name: the quota's compact title, or "5h", "7d";
        /// inside a group, without the group's own words ("Spark 7d", not "Codex Spark 7d").
        public let window: String
        /// The share left, as the Mac shows it (whole percent, rounded down).
        public let percentLeft: Int
        public let resetsAt: Date?
        /// The window's length in seconds, when the data source states it.
        public let windowSeconds: Double?
        /// `healthy`, `warning`, `critical` or `depleted`, under the person's policy.
        public let status: String
        /// Ahead of an even pace: the Mac's "Running hot".
        public let runningHot: Bool
        /// Where the bar would end at an even pace (0–100), when the window is known.
        public let tick: Double?
        /// When a limit running hot reaches 0 at its pace: ClaudeBar's forecast.
        public let runsOutAt: Date?
        /// Whether the strip shows it: the tool's shortest window, or a limit that needs you.
        public let strip: Bool
    }

    /// The tool's limits besides its headline, and how many of them need you.
    public struct Others: Equatable, Sendable, Codable {
        public let count: Int
        /// Those that aren't healthy.
        public let attention: Int
    }

    /// A note the Mac's card shows beside a tool's limits
    /// (`UsageSnapshot.extensionMetrics`): omp's saved resets, a balance, an
    /// account it signed out; Codex's resets and credits.
    public struct Note: Equatable, Sendable, Codable {
        /// What it counts, for a login's own note ("Usage limit resets"), the
        /// Mac's metric card heading; nil for a group's, which the Mac shows
        /// as its text alone ("1 saved reset · next expires Nov 7").
        public let label: String?
        public let value: String
        /// "available", "credits"; empty when the value says it all.
        public let unit: String
        /// When what it counts starts over (a month's AI credits), when the
        /// data source says; left out of the JSON when it doesn't.
        public let resetsAt: Date?

        public init(label: String?, value: String, unit: String, resetsAt: Date? = nil) {
            self.label = label
            self.value = value
            self.unit = unit
            self.resetsAt = resetsAt
        }
    }

    public struct Tool: Equatable, Sendable, Codable {
        /// The login's lineup id, or `<login>/<group>` for a group.
        public let id: String
        /// The aggregator's section these limits belong to ("Codex", "Claude · work").
        public let group: String?
        /// The login a group's limits were read through (`omp`).
        public let via: String?
        public let lines: [Line]
        /// The index in `lines` of the limit that stops the person first;
        /// `nil` when the tool has no limit with a share.
        public let headline: Int?
        public let others: Others
        /// When the earliest of its limits at 0 comes back.
        public let outUntil: Date?
        public let runningHot: Bool
        /// When its numbers were read.
        public let readAt: Date
        /// Its notes, in ClaudeBar's order.
        public let notes: [Note]
        /// The login's plan, as its badge says it (`ULTRA`, `MAX`, `PRO`).
        public let tier: String?
        /// One of its notes says omp signed the account out.
        public let signedOut: Bool

        /// A group with notes and no limit to draw: an account omp measures
        /// nothing for, a balance it writes as a note, one it signed out.
        var notesOnly: Bool { group != nil && lines.isEmpty && !notes.isEmpty }
    }

    public let tools: [Tool]
    /// The worst status of every line, for the taskbar dot.
    public let worst: String

    /// A reading put together from tools already read: a distro's, merged
    /// with this PC's (`WslLineup`).
    init(tools: [Tool], worst: String) {
        self.tools = tools
        self.worst = worst
    }

    public init(snapshots: [UsageSnapshot], policy: StatusPolicy) {
        let now = Date()
        var worst = QuotaStatus.healthy
        tools = snapshots.flatMap { snapshot in
            Self.sections(of: snapshot).map { group, all, notes in
                // A balance with no ceiling has no share to draw; the window shows it.
                let quotas = all.filter { !$0.isBalance && $0.percentLeft != nil }
                let shortest = quotas.min { ($0.windowDuration ?? .infinity) < ($1.windowDuration ?? .infinity) }
                let statuses = quotas.map { $0.status(under: policy, at: now) }
                worst = max(worst, statuses.max() ?? .healthy)
                let lines = zip(quotas, statuses).map { quota, status in
                    let hot = quota.pace(at: now) == .ahead
                    // The Mac's name for it in tight places: a stated window's length, else its name.
                    let label = QuotaLabel(quota).short
                    return Line(
                        key: quota.quotaType.quotaKey,
                        window: group.map { Self.title(label, in: $0) } ?? label,
                        percentLeft: Int(quota.percentLeft ?? quota.percentRemaining),
                        resetsAt: quota.resetsAt,
                        windowSeconds: quota.windowDuration,
                        status: status.name,
                        runningHot: hot,
                        tick: quota.expectedProgressPercent(mode: .remaining),
                        runsOutAt: quota.forecast(at: now).flatMap(\.runsOutIn).map { now.addingTimeInterval($0) },
                        strip: quota == shortest || status != .healthy || hot
                    )
                }
                let headline = Self.headline(of: quotas, statuses: statuses, lines: lines)
                let others = statuses.indices.filter { $0 != headline }
                let out = zip(quotas, lines).filter { $0.1.status == "depleted" }.compactMap { $0.0.resetsAt }.min()
                return Tool(id: group.map { "\(snapshot.providerId)/\($0)" } ?? snapshot.providerId,
                            group: group, via: group == nil ? nil : snapshot.providerId, lines: lines, headline: headline,
                            others: Others(count: others.count, attention: others.filter { statuses[$0] != .healthy }.count),
                            outUntil: out, runningHot: lines.contains(where: \.runningHot), readAt: snapshot.capturedAt,
                            notes: notes, tier: snapshot.accountTier?.badgeText,
                            signedOut: notes.contains { $0.value.hasPrefix(Self.signedOut) })
            }
        }
        self.worst = worst.name
    }

    /// What omp's mapping writes for an account it signed out
    /// (`omp-usage.js`: `Signed out · <cause> · run omp login`). The note is
    /// all ClaudeBar says of it, so its words are the signal.
    static let signedOut = "Signed out"

    /// A tool's limits by group, in the order the groups first appear (the
    /// Mac's `UsageSnapshot.quotaGroups`); those without a group are one
    /// section of their own, named by none. A tool with no limits is one section.
    /// Each note joins its group's section (a group with notes alone comes
    /// after those with limits, as `quotaGroups` orders it); a login's own
    /// note, with no group, joins the section with none, which it makes when
    /// every limit has a group.
    private static func sections(of snapshot: UsageSnapshot) -> [(group: String?, quotas: [UsageQuota], notes: [Note])] {
        var sections: [(group: String?, quotas: [UsageQuota], notes: [Note])] = []
        func section(_ group: String?) -> Int {
            if let index = sections.firstIndex(where: { $0.group == group }) { return index }
            sections.append((group, [], []))
            return sections.count - 1
        }
        for quota in snapshot.quotas { sections[section(quota.group)].quotas.append(quota) }
        for metric in snapshot.extensionMetrics ?? [] {
            // The Mac shows a group's note as its text alone, a login's own with its label.
            sections[section(metric.group)].notes.append(Note(label: metric.group == nil ? metric.label : nil, value: metric.value, unit: metric.unit,
                                                              resetsAt: metric.resetsAt))
        }
        return sections.isEmpty ? [(nil, [], [])] : sections
    }

    /// A limit's title inside its group: its label without the words the group
    /// already says, the product first and the account after ` · `, as omp's
    /// mapping builds both (`Claude 5h · work` in `Claude · work` is `5h`).
    static func title(_ label: String, in group: String) -> String {
        let parts = group.components(separatedBy: " · ")
        var title = label
        if parts.count > 1 {
            title = title.replacingOccurrences(of: " · " + parts.dropFirst().joined(separator: " · "), with: "")
        }
        if title.hasPrefix(parts[0] + " ") { title = String(title.dropFirst(parts[0].count + 1)) }
        return title.isEmpty ? label : title
    }

    /// The limit that stops the person first: the worst status, then one
    /// running hot, then the least left, then the soonest reset. The first
    /// listed wins a full tie.
    private static func headline(of quotas: [UsageQuota], statuses: [QuotaStatus], lines: [Line]) -> Int? {
        quotas.indices.min { a, b in
            if statuses[a] != statuses[b] { return statuses[a] > statuses[b] }
            if lines[a].runningHot != lines[b].runningHot { return lines[a].runningHot }
            let left = (quotas[a].percentLeft ?? 0, quotas[b].percentLeft ?? 0)
            if left.0 != left.1 { return left.0 < left.1 }
            return (quotas[a].resetsAt ?? .distantFuture) < (quotas[b].resetsAt ?? .distantFuture)
        }
    }
}

private extension Forecast {
    /// Seconds until it runs out, when it runs out before the reset.
    var runsOutIn: TimeInterval? {
        guard case .runsOut(let after, _) = self else { return nil }
        let parts = after.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

private extension QuotaStatus {
    var name: String {
        switch self {
        case .healthy: "healthy"
        case .warning: "warning"
        case .critical: "critical"
        case .depleted: "depleted"
        }
    }
}
