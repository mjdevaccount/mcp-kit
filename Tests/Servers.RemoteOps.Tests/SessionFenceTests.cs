namespace Mcp.Servers.RemoteOps.Tests;

using Mcp.Servers.RemoteOps;

/// <summary>
/// Pure fence-math tests with pinned UTC instants. The window mirrors deploy-bluegreen.sh:
/// Mon-Fri 09:15 (inclusive) - 16:35 (exclusive) ET. Instants span both EDT (UTC-4) and
/// EST (UTC-5) so the zone conversion itself is under test, and a weekend + the bash
/// boundary semantics are covered. (Holiday-unaware BY DESIGN — the calendar-aware twin
/// lives on the host, behind its fence route.)
/// </summary>
public class SessionFenceTests
{
    private static DateTimeOffset Utc(int y, int mo, int d, int h, int mi)
        => new(y, mo, d, h, mi, 0, TimeSpan.Zero);

    // ── window boundaries, EDT (summer: ET = UTC-4) ──────────────────────────
    // Mon 2026-07-06 (a regular session Monday)

    [Fact]
    public void Before_0915_is_open() =>
        Assert.False(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 6, 13, 14))); // 09:14 ET

    [Fact]
    public void At_0915_is_fenced() =>
        Assert.True(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 6, 13, 15)));  // 09:15 ET inclusive

    [Fact]
    public void Midday_is_fenced() =>
        Assert.True(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 6, 16, 0)));   // 12:00 ET

    [Fact]
    public void At_1634_is_fenced() =>
        Assert.True(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 6, 20, 34)));  // 16:34 ET

    [Fact]
    public void At_1635_is_open() =>
        Assert.False(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 6, 20, 35))); // 16:35 ET exclusive (bash -lt)

    [Fact]
    public void Late_evening_is_open() =>
        Assert.False(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 7, 2, 0)));   // 22:00 ET Mon

    // ── EST (winter: ET = UTC-5) — the DST half of the conversion ────────────
    // Mon 2026-12-14

    [Fact]
    public void Winter_midday_is_fenced() =>
        Assert.True(TestOptions.Fence.IsInFenceWindow(Utc(2026, 12, 14, 17, 0))); // 12:00 EST

    [Fact]
    public void Winter_0914_is_open() =>
        Assert.False(TestOptions.Fence.IsInFenceWindow(Utc(2026, 12, 14, 14, 14))); // 09:14 EST

    [Fact]
    public void Winter_1435_utc_would_be_fenced_in_summer_but_is_0935_est() =>
        Assert.True(TestOptions.Fence.IsInFenceWindow(Utc(2026, 12, 14, 14, 35))); // 09:35 EST — fenced

    // ── weekends: never fenced, even at midday ET ────────────────────────────

    [Fact]
    public void Saturday_midday_is_open() =>
        Assert.False(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 4, 16, 0)));  // Sat 12:00 EDT

    [Fact]
    public void Sunday_midday_is_open() =>
        Assert.False(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 5, 16, 0)));  // Sun 12:00 EDT

    // ── UTC-date vs ET-date disagreement (late-evening ET rolls the UTC day) ─

    [Fact]
    public void Friday_evening_et_is_saturday_utc_and_open() =>
        Assert.False(TestOptions.Fence.IsInFenceWindow(Utc(2026, 7, 11, 2, 0)));  // Fri 22:00 EDT = Sat UTC

    // ── Check(): refusal only inside the window and only without a reason ────

    [Fact]
    public void Check_refuses_in_window_without_reason()
    {
        var msg = TestOptions.Fence.Check(Utc(2026, 7, 6, 16, 0), emergency: "");
        Assert.NotNull(msg);
        Assert.Contains("REFUSED", msg);
        Assert.Contains("emergency", msg);
    }

    [Fact]
    public void Check_allows_in_window_with_reason() =>
        Assert.Null(TestOptions.Fence.Check(Utc(2026, 7, 6, 16, 0), emergency: "site down"));

    [Fact]
    public void Check_ignores_whitespace_reason() =>
        Assert.NotNull(TestOptions.Fence.Check(Utc(2026, 7, 6, 16, 0), emergency: "   "));

    [Fact]
    public void Check_allows_out_of_window_without_reason() =>
        Assert.Null(TestOptions.Fence.Check(Utc(2026, 7, 6, 2, 0), emergency: null));

    // ── Decide(): the box's answer first, the static window only when it did not look ──

    private static readonly DateTimeOffset Mid = Utc(2026, 7, 6, 16, 0);    // Mon 12:00 EDT
    private static readonly DateTimeOffset Night = Utc(2026, 7, 7, 2, 0);   // Mon 22:00 EDT

    [Theory]
    // a fence that LOOKED is obeyed both ways, whatever the static window says
    [InlineData("""{"ok":true,"allowed":true,"decision":{"reason":"holiday"}}""", false, false)]
    [InlineData("""{"ok":true,"allowed":false,"decision":{"reason":"blackout"}}""", true, true)]
    // could not look -> the static window: refuses at midday, allows at night
    [InlineData("""{"ok":false,"blind":true,"exit_code":2}""", true, false)]
    [InlineData("""ERROR (HTTP 404): {"detail":"Not Found"}""", true, false)]
    [InlineData("ERROR: ops-api request timed out after 20s (GET /ops/fence).", true, false)]
    [InlineData("""{"ok":true}""", true, false)]                        // no allowed key
    [InlineData("""{"ok":true,"allowed":"yes"}""", true, false)]        // allowed not a bool
    [InlineData("""{"ok":"true","allowed":true}""", true, false)]       // ok not a bool
    [InlineData("""[{"ok":true,"allowed":true}]""", true, false)]       // not an object
    [InlineData("""{"ok":true,"allowed":tr""", true, false)]            // torn body
    [InlineData("", true, false)]
    [InlineData(null, true, false)]
    public void Decide_obeys_a_fence_that_looked_and_falls_back_otherwise(
        string? body, bool refusedAtMidday, bool refusedAtNight)
    {
        Assert.Equal(refusedAtMidday, TestOptions.Fence.Decide(body, "service", Mid, emergency: "") is not null);
        Assert.Equal(refusedAtNight, TestOptions.Fence.Decide(body, "service", Night, emergency: "") is not null);
    }

    [Fact]
    public void Decide_box_allow_at_midday_is_null_and_box_refusal_at_night_names_the_reason()
    {
        Assert.Null(TestOptions.Fence.Decide("""{"ok":true,"allowed":true}""", "service", Mid, ""));
        var msg = TestOptions.Fence.Decide(
            """{"ok":true,"allowed":false,"decision":{"reason":"pad before open","next_open_window":"2026-07-07T20:35:00Z"}}""",
            "grounder", Night, "");
        Assert.NotNull(msg);
        Assert.StartsWith("REFUSED: market hours", msg);
        Assert.Contains("'grounder'", msg);
        Assert.Contains("pad before open", msg);
        Assert.Contains("2026-07-07T20:35:00Z", msg);
        Assert.Contains("emergency", msg);
    }

    [Fact]
    public void Decide_fallback_says_the_box_could_not_answer_and_caps_the_body()
    {
        var msg = TestOptions.Fence.Decide("ERROR: " + new string('x', 5000), "adhoc", Mid, "");
        Assert.NotNull(msg);
        Assert.StartsWith("REFUSED: market hours", msg);
        Assert.Contains("could not answer for tier 'adhoc'", msg);
        Assert.True(msg.Length < 900, $"fallback text not capped: {msg.Length}");
    }

    [Fact]
    public void Decide_emergency_crosses_both_refusals()
    {
        Assert.Null(TestOptions.Fence.Decide("""{"ok":true,"allowed":false}""", "service", Night, "site down"));
        Assert.Null(TestOptions.Fence.Decide("ERROR: unreachable", "service", Mid, "site down"));
    }
}
