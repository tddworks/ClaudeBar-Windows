using System.Text.Json.Nodes;
using ClaudeBar;

namespace ClaudeBar.Tests;

/// *Uploaded N min ago* on the Leaderboard page and in Settings, while the window stays open.
[TestClass]
public sealed class UploadAgeTests
{
    private static readonly DateTimeOffset Uploaded = new(2027, 1, 1, 8, 10, 0, TimeSpan.Zero);

    private static JsonObject State(long count, DateTimeOffset? lastUpload, bool joined = true, int refused = 0, bool copied = false) => new()
    {
        ["count"] = count, ["joined"] = joined, ["refused"] = refused, ["copiedKey"] = copied,
        ["lastUpload"] = lastUpload?.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'"),
    };

    [TestMethod]
    public void Should_move_with_the_clock_from_the_same_state()
    {
        var state = State(1, Uploaded);

        string At(TimeSpan later) => UploadAge.Of(state, Uploaded + later).Status;

        Assert.AreEqual("Uploaded just now · every hour", At(TimeSpan.FromSeconds(59)));
        Assert.AreEqual("Uploaded 30 min ago · every hour", At(TimeSpan.FromMinutes(30)));
        Assert.AreEqual("Uploaded 42 min ago · every hour", At(TimeSpan.FromMinutes(42)));
        Assert.AreEqual("Uploaded 1 hour ago · every hour", At(TimeSpan.FromMinutes(60)));
        Assert.AreEqual("Uploaded yesterday · every hour", At(TimeSpan.FromHours(25)));
        Assert.AreEqual("Last upload 42 min ago. A missed hour is caught up next time.", UploadAge.Of(state, Uploaded.AddMinutes(42)).Detail);
        Assert.AreEqual(UploadMark.Good, UploadAge.Of(state, Uploaded.AddHours(24)).Mark);
        Assert.AreEqual(UploadMark.Caution, UploadAge.Of(state, Uploaded.AddHours(25)).Mark);
    }

    /// v0.1.19 on 2026-11-22: 30 min at 08:52, a minute after the scheduled task had uploaded.
    [TestMethod]
    public void Should_follow_an_upload_the_scheduled_task_made()
    {
        var held = State(1, Uploaded, refused: 2);

        Assert.IsTrue(UploadAge.Follow(held, State(2, Uploaded.AddMinutes(41))));

        Assert.AreEqual("Uploaded 1 min ago · every hour", UploadAge.Of(held, Uploaded.AddMinutes(42)).Status);
        Assert.IsFalse(UploadAge.Follow(held, State(3, Uploaded.AddMinutes(41))));
    }

    [TestMethod]
    public void Should_follow_the_first_upload()
    {
        var held = State(1, null);

        Assert.IsTrue(UploadAge.Follow(held, State(2, Uploaded)));

        Assert.AreEqual("Uploaded 5 min ago · every hour", UploadAge.Of(held, Uploaded.AddMinutes(5)).Status);
    }

    [TestMethod]
    public void Should_keep_a_newer_upload_from_a_state_read_before_it()
    {
        var held = State(5, Uploaded.AddMinutes(41));

        Assert.IsFalse(UploadAge.Follow(held, State(4, Uploaded)));

        Assert.AreEqual("Uploaded 1 min ago · every hour", UploadAge.Of(held, Uploaded.AddMinutes(42)).Status);
    }

    /// A settings file that can't be read answers as no membership: the age still moves, from the last one known.
    [TestMethod]
    public void Should_keep_the_last_upload_known_when_the_settings_file_could_not_be_read()
    {
        var held = State(1, Uploaded);

        Assert.IsFalse(UploadAge.Follow(held, State(2, null, joined: false)));

        Assert.IsTrue(held["joined"]!.GetValue<bool>());
        Assert.AreEqual("Uploaded 42 min ago · every hour", UploadAge.Of(held, Uploaded.AddMinutes(42)).Status);
    }

    [TestMethod]
    public void Should_not_bring_back_a_membership_the_person_has_left()
    {
        var held = State(3, null, joined: false);

        Assert.IsFalse(UploadAge.Follow(held, State(2, Uploaded)));
        Assert.IsFalse(UploadAge.Follow(held, State(4, Uploaded)));

        Assert.IsFalse(held["joined"]!.GetValue<bool>());
        Assert.IsNull(held["lastUpload"]);
        Assert.IsFalse(UploadAge.Follow(null, State(1, Uploaded)));
    }

    [TestMethod]
    public void Should_say_when_nothing_was_uploaded_yet()
    {
        var shown = UploadAge.Of(State(1, null), Uploaded);

        Assert.AreEqual("Not uploaded yet · every hour", shown.Status);
        Assert.AreEqual("Nothing uploaded yet. A missed hour is caught up next time.", shown.Detail);
        Assert.AreEqual(UploadMark.None, shown.Mark);
    }

    /// An upload ahead of the clock by more than a correction of it: its age isn't known, and *just now* would be wrong for hours.
    [TestMethod]
    public void Should_not_guess_an_age_once_the_clock_was_set_back()
    {
        var state = State(1, Uploaded);

        Assert.AreEqual("Uploaded just now · every hour", UploadAge.Of(state, Uploaded.AddSeconds(-30)).Status);
        var shown = UploadAge.Of(state, Uploaded.AddHours(-3));
        Assert.AreEqual("Uploaded before the clock was set back · every hour", shown.Status);
        Assert.AreEqual("Last upload before the clock was set back. A missed hour is caught up next time.", shown.Detail);
    }

    /// The upload made after the clock was set back is the newer one, though its time is earlier.
    [TestMethod]
    public void Should_follow_an_upload_made_after_the_clock_was_set_back()
    {
        var held = State(1, Uploaded);

        Assert.IsTrue(UploadAge.Follow(held, State(2, Uploaded.AddHours(-3))));

        Assert.AreEqual("Uploaded 2 min ago · every hour", UploadAge.Of(held, Uploaded.AddHours(-3).AddMinutes(2)).Status);
    }

    [TestMethod]
    public void Should_say_a_copied_key_uploads_nothing_and_which_days_were_refused()
    {
        Assert.AreEqual("Not uploading · the key is a copy", UploadAge.Of(State(1, Uploaded, refused: 2, copied: true), Uploaded).Status);
        Assert.AreEqual(UploadMark.Caution, UploadAge.Of(State(1, Uploaded, copied: true), Uploaded).Mark);
        Assert.AreEqual("Uploaded just now · every hour · 2 days refused, sent again each hour", UploadAge.Of(State(1, Uploaded, refused: 2), Uploaded).Status);
    }
}
