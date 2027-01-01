using System.Globalization;
using System.Text.Json.Nodes;

namespace ClaudeBar;

internal enum UploadMark { Good, None, Caution }

/// When this PC last uploaded, as the Leaderboard page and Settings say it,
/// from `cbw_state`'s "state" and the time now.
internal static class UploadAge
{
    /// The Leaderboard's line, Settings' line, and the mark beside the first.
    internal sealed record Shown(string Status, string Detail, UploadMark Mark);

    internal static Shown Of(JsonObject state, DateTimeOffset now)
    {
        var refused = state["refused"]?.GetValue<int>() ?? 0;
        TimeSpan? since = state["lastUpload"] is JsonNode at ? now - DateTimeOffset.Parse(at.GetValue<string>(), CultureInfo.InvariantCulture) : null;
        var copied = state["copiedKey"]?.GetValue<bool>() == true;
        var status = copied ? "Not uploading · the key is a copy"
            : since is { } age ? $"Uploaded {Ago(age)} · every hour" : "Not uploaded yet · every hour";
        if (refused > 0 && !copied) status += $" · {Count(refused, "day")} refused, sent again each hour";
        var detail = (since is { } last ? $"Last upload {Ago(last)}." : "Nothing uploaded yet.") + " A missed hour is caught up next time.";
        return new Shown(status, detail, copied || since > TimeSpan.FromDays(1) ? UploadMark.Caution : since is null ? UploadMark.None : UploadMark.Good);
    }

    /// Brings the last upload and the refused days of `read`, a state read
    /// later, into `held`, the one the window shows; answers whether they
    /// changed. Not from one read earlier ("count"), by order and not by
    /// `lastUpload`, which a clock set back makes earlier. Not once the
    /// person has left, and not from one without a membership: the settings
    /// file couldn't be read, or the membership ended elsewhere.
    internal static bool Follow(JsonObject? held, JsonObject read)
    {
        if (held is null || !Joined(held) || !Joined(read) || Order(read) <= Order(held)) return false;
        var changed = false;
        foreach (var field in new[] { "count", "lastUpload", "refused" })
        {
            if (JsonNode.DeepEquals(held[field], read[field])) continue;
            held[field] = read[field]?.DeepClone();
            changed |= field != "count";
        }
        return changed;
    }

    private static bool Joined(JsonObject state) => state["joined"]?.GetValue<bool>() == true;

    private static long Order(JsonObject state) => state["count"]?.GetValue<long>() ?? 0;

    /// How long ago, in the app's own words rather than the system's date
    /// format, so every line reads in one language. An upload over a minute
    /// ahead of now was made before the clock was set back: how long ago isn't known.
    private static string Ago(TimeSpan since)
    {
        if (since < TimeSpan.FromMinutes(-1)) return "before the clock was set back";
        if (since < TimeSpan.FromMinutes(1)) return "just now";
        if (since < TimeSpan.FromHours(1)) return $"{(long)since.TotalMinutes} min ago";
        if (since < TimeSpan.FromDays(1)) return $"{Count((long)since.TotalHours, "hour")} ago";
        return since < TimeSpan.FromDays(2) ? "yesterday" : $"{Count((long)since.TotalDays, "day")} ago";
    }

    private static string Count(long count, string noun) => count == 1 ? $"1 {noun}" : $"{count} {noun}s";
}
