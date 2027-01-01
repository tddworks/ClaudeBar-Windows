using System.Globalization;

namespace ClaudeBar;

/// The HUD's words for time and for each limit (docs/plans/2026-10-13-hud-design.md):
/// short on the HUD itself, whole sentences for UI Automation.
internal static class HudText
{
    /// The time to a reset, as the HUD's last column shows it: `14m`, `2h 14m`,
    /// `3d 6h`. A part minute counts as a whole one, so it never says `0m`
    /// while the limit hasn't reset yet.
    internal static string Until(TimeSpan left)
    {
        if (left <= TimeSpan.Zero) return "now";
        var minutes = (long)Math.Ceiling(left.TotalMinutes);
        if (minutes < 60) return $"{minutes}m";
        if (minutes < 24 * 60) return $"{minutes / 60}h {minutes % 60:00}m";
        return $"{minutes / (24 * 60)}d {minutes % (24 * 60) / 60}h";
    }

    /// The same, in words: `2 hours 14 minutes`.
    internal static string SpokenUntil(TimeSpan left)
    {
        if (left <= TimeSpan.Zero) return "now";
        var minutes = (long)Math.Ceiling(left.TotalMinutes);
        if (minutes < 60) return Count(minutes, "minute");
        if (minutes < 24 * 60) return minutes % 60 == 0 ? Count(minutes / 60, "hour") : $"{Count(minutes / 60, "hour")} {Count(minutes % 60, "minute")}";
        var hours = minutes % (24 * 60) / 60;
        return hours == 0 ? Count(minutes / (24 * 60), "day") : $"{Count(minutes / (24 * 60), "day")} {Count(hours, "hour")}";
    }

    /// A clock time in the PC's own format: `14:30`, or `2:30 PM`.
    internal static string Clock(DateTimeOffset at, CultureInfo culture) => at.ToLocalTime().ToString("t", culture);

    /// What a line's last column says: when it's back, as a clock time, for a
    /// limit at 0; otherwise the time to its reset; nothing when it has none.
    internal static string Reset(int percentLeft, DateTimeOffset? resetsAt, DateTimeOffset now, CultureInfo culture) => resetsAt switch
    {
        null => "",
        { } at when percentLeft <= 0 => $"back {Clock(at, culture)}",
        { } at => Until(at - now),
    };

    /// A window's name in words: one that says only its length by its length,
    /// stated by the reading when it says (`5-hour limit`, `7-day limit`), any
    /// other by every word it has (`Spark 7d limit`, `Opus limit`).
    internal static string LimitName(string window, double? seconds)
    {
        if (!Lengths.IsMatch(window)) return $"{window} limit";
        if (seconds is > 0 and var length)
        {
            var whole = (long)length;
            if (whole % 86_400 == 0) return $"{whole / 86_400}-day limit";
            if (whole % 3_600 == 0) return $"{whole / 3_600}-hour limit";
            if (whole % 60 == 0) return $"{whole / 60}-minute limit";
        }
        if (window.Length > 1 && long.TryParse(window[..^1], out var count))
        {
            switch (window[^1])
            {
                case 'd': return $"{count}-day limit";
                case 'h': return $"{count}-hour limit";
                case 'm': return $"{count}-minute limit";
            }
        }
        return $"{window} limit";
    }

    /// A window that says nothing but its length: `5h`, `7d`, `1mo`, `month`, `weekly`.
    private static readonly System.Text.RegularExpressions.Regex Lengths = new(
        @"^(\d+\s*(m|min|h|d|w|mo)|session|hour|hourly|day|daily|week|weekly|month|monthly)$",
        System.Text.RegularExpressions.RegexOptions.IgnoreCase | System.Text.RegularExpressions.RegexOptions.CultureInvariant);

    /// The sentence UI Automation reads for a line: `Claude, 5-hour limit: 62%
    /// left, resets in 2 hours 14 minutes`.
    internal static string Sentence(string tool, HudData.Line line, DateTimeOffset now, CultureInfo culture)
    {
        var text = $"{tool}, {LimitName(line.Window, line.WindowSeconds)}: ";
        text += line.PercentLeft <= 0
            ? "used up" + (line.ResetsAt is { } back ? $", back at {Clock(back, culture)}" : "")
            : $"{line.PercentLeft}% left" + (line.ResetsAt is { } reset ? $", resets in {SpokenUntil(reset - now)}" : "");
        if (line.RunningHot) text += ", running hot";
        return text;
    }

    /// A note in one line, as the Mac's card says it: a login's own with its
    /// label and unit (`Credits: 59,691 credits`), a group's as its text alone.
    internal static string NoteText(HudData.Note note) =>
        note.Label is null ? note.Value : $"{note.Label}: {note.Value}" + (note.Unit == "" ? "" : $" {note.Unit}");

    /// What a tool with no limit to draw says on the HUD: its count, and the
    /// time to when it starts over (`3,293 AI credits used · 12d 4h`), with its
    /// label when no unit says what it counts (`Credits: Unlimited`); without
    /// a count, `no limits to show`.
    internal static string NoLimits(HudData.Note? count, DateTimeOffset now) =>
        count is null ? "no limits to show" : CountText(count) + (count.ResetsAt is { } at ? $" · {Until(at - now)}" : "");

    /// The same, in words: `3,293 AI credits used, resets in 12 days 4 hours`.
    internal static string SpokenNoLimits(HudData.Note? count, DateTimeOffset now) =>
        count is null ? "no limits to show" : CountText(count) + SpokenReset(count, now);

    /// When a note's count starts over, after its words: `, resets in 12 days 4 hours`; nothing when it never does.
    internal static string SpokenReset(HudData.Note note, DateTimeOffset now) =>
        note.ResetsAt is { } at ? $", resets in {SpokenUntil(at - now)}" : "";

    private static string CountText(HudData.Note note) => note.Unit == "" ? NoteText(note) : $"{note.Value} {note.Unit}";

    /// A stopped distro's tool, whose numbers are its last reading's
    /// (docs/plans/2026-11-03-wsl-design.md): `WSL isn't running · numbers from 14:05`.
    internal static string NotRunning(DateTimeOffset? readAt, CultureInfo culture) =>
        readAt is { } at ? $"WSL isn't running · numbers from {Clock(at, culture)}" : "WSL isn't running";

    /// The same, as Narrator says it: `Claude · WSL: WSL isn't running. These are its numbers from 14:05.`
    internal static string NotRunningSentence(string tool, DateTimeOffset? readAt, CultureInfo culture) =>
        readAt is { } at ? $"{tool}: WSL isn't running. These are its numbers from {Clock(at, culture)}." : $"{tool}: WSL isn't running.";

    /// How long ago the numbers were read: `just now`, `1m ago`, `2h ago`.
    /// The other limits of a tool, after its headline: `+12`, or `+2 low`
    /// when some of them aren't healthy; nothing when it has no others.
    internal static string Others(int count, int attention) =>
        count == 0 ? "" : attention > 0 ? $"+{attention} low" : $"+{count}";

    /// A time ahead, short: `3:40 PM` within a day, `Thu 3:40 PM` after.
    internal static string When(DateTimeOffset at, DateTimeOffset now, CultureInfo culture) =>
        at - now < TimeSpan.FromDays(1) ? Clock(at, culture) : $"{at.ToLocalTime().ToString("ddd", culture)} {Clock(at, culture)}";

    /// The same, as a sentence says it: `at 3:40 PM`, `on Thursday at 3:40 PM`.
    internal static string SpokenWhen(DateTimeOffset at, DateTimeOffset now, CultureInfo culture) =>
        at - now < TimeSpan.FromDays(1) ? $"at {Clock(at, culture)}" : $"on {at.ToLocalTime().ToString("dddd", culture)} at {Clock(at, culture)}";

    internal static string Ago(TimeSpan since) =>
        since < TimeSpan.FromMinutes(1) ? "just now"
        : since < TimeSpan.FromHours(1) ? $"{(long)since.TotalMinutes}m ago"
        : since < TimeSpan.FromDays(1) ? $"{(long)since.TotalHours}h ago"
        : $"{(long)since.TotalDays}d ago";

    private static string Count(long count, string noun) => count == 1 ? $"1 {noun}" : $"{count} {noun}s";
}
