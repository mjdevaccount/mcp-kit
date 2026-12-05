using Microsoft.Extensions.Time.Testing;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// A new build that answers the handshake and LISTS tools, then dies young, must not take the
/// tools away: the session goes back to the previous build and the bad one is not retried until
/// current.txt changes (review 2026-11-14, finding 2).
///
/// ON A FAKE CLOCK. Every window here -- the probation, a child's DieAfterList and InitDelay, the
/// drain and exit grace -- runs on the relay's TimeProvider and passes only when the test moves it
/// (Harness.AdvanceUntilAsync, never past its cap). So "the new build died ON probation" and "the
/// old child is still the way back" hold by construction: the windows that must not expire are
/// longer than any cap that runs while they are open. The previous wall-clock version measured the
/// runner (a 2s probation that a loaded CI host could outlive before the test even looked).
/// </summary>
public class ProbationTests
{
    private static readonly TimeSpan Probation = TimeSpan.FromMinutes(5);

    private static Harness New(InProcLauncher l, TimeSpan probation) =>
        new(Harness.Fast(o => o with
        {
            // Longer than every cap below: a handshake held by a child's InitDelay never times out.
            InitTimeout = TimeSpan.FromMinutes(30),
            ExitGrace = TimeSpan.FromMilliseconds(500), RetryBackoff = [TimeSpan.FromMilliseconds(200)],
            ProbationWindow = probation,
        }), l, clock: new FakeTimeProvider());

    /// <summary>The state written by the switch to <paramref name="build"/> (it may die right after: read the history).</summary>
    private static bool Served(Harness h, string build) => h.Sink.History().Any(s => s.ChildBuild == build);

    [Fact]
    public async Task A_build_that_dies_on_probation_sends_the_session_back_to_the_still_running_old_child()
    {
        var l = new InProcLauncher { Behavior = (_, build) => build == "build2" ? new FakeBehavior { DieAfterList = TimeSpan.FromSeconds(30) } : new FakeBehavior() };
        await using var h = New(l, Probation);
        await h.InitializeAsync();
        var oldPid = h.Relay.ActivePid;
        h.Register("build2");
        // Moved at most 1 min: build2 dies 30s after it listed, well inside its 5 min probation.
        await h.AdvanceUntilAsync(() => Served(h, "build2") && h.Relay.ActivePid == oldPid && h.Sink.Last?.BadBuild == "build2",
            "build2 served, died on probation, back on the old child", cap: TimeSpan.FromMinutes(1));

        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        var s = h.Sink.Last!;
        Assert.Equal("build2", s.BadBuild);
        Assert.Equal(("probation", "failed"), (s.LastSwap!.Reason, s.LastSwap.Result));
        Assert.Equal("build1", s.ChildBuild);
        // Announced both ways: to the new build, and back.
        await h.WaitUntilAsync(() => h.ListChangedCount() == 2, "two list_changed");

        // NOT retried while current.txt still names it: ten whole watcher decisions, each past a backoff.
        await h.WatcherTicksAsync(10, cap: TimeSpan.FromMinutes(2));
        Assert.Equal(2, l.Launched.Count);
        Assert.Equal(oldPid, h.Relay.ActivePid);

        // A new registration is tried at once.
        h.Register("build3");
        await h.AdvanceUntilAsync(() => Served(h, "build3"), "build3 served", cap: TimeSpan.FromMinutes(1));
        Assert.Equal("echo:build3", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task With_the_old_child_gone_a_probation_death_respawns_the_previous_DLL()
    {
        var l = new InProcLauncher { Behavior = (_, build) => build == "build2" ? new FakeBehavior { DieAfterList = TimeSpan.FromMinutes(2) } : new FakeBehavior() };
        await using var h = New(l, Probation);
        await h.InitializeAsync();
        var old = l.Launched.First();
        h.Register("build2");
        // Capped at 1 min: build2 (dies 2 min after it listed) is still serving when the old one goes.
        await h.AdvanceUntilAsync(() => Served(h, "build2"), "build2 served", cap: TimeSpan.FromMinutes(1));
        old.Die();   // the old process is gone before the new build fails
        await h.WaitUntilAsync(() => h.Relay.LiveChildren == 1, "the old child gone");
        Assert.Equal("build2", GatewayPointer.BuildOf(h.Relay.ActiveDll));
        await h.AdvanceUntilAsync(() => h.Sink.Last?.BadBuild == "build2" && GatewayPointer.BuildOf(h.Relay.ActiveDll) == "build1",
            "build2 died on probation, build1 respawned", cap: TimeSpan.FromMinutes(4));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        Assert.Equal("build2", h.Sink.Last!.BadBuild);
        Assert.Equal(SpawnKind.Respawn, h.Kinds.Last());
        Assert.Equal(3, l.Launched.Count);
    }

    [Fact]
    public async Task A_second_registration_during_probation_keeps_the_last_PROVEN_build_as_the_way_back()
    {
        // Two registrations of a bad build in quick succession (register.ps1 re-run, or one write
        // seen as two stamps): the first probationary child must not become the fallback.
        var l = new InProcLauncher { Behavior = (_, build) => build == "build2" ? new FakeBehavior { DieAfterList = TimeSpan.FromMinutes(2) } : new FakeBehavior() };
        await using var h = New(l, Probation);
        await h.InitializeAsync();
        var oldPid = h.Relay.ActivePid;
        h.Register("build2");
        // Two caps of 30s: the first build2 child (dies 2 min after it listed) is alive for both.
        await h.AdvanceUntilAsync(() => h.Sink.Last?.SwapsOk == 1, "first swap", cap: TimeSpan.FromSeconds(30));
        h.Register("build2");
        await h.AdvanceUntilAsync(() => h.Sink.Last?.SwapsOk == 2, "second swap", cap: TimeSpan.FromSeconds(30));
        Assert.Equal("build1", GatewayPointer.BuildOf(h.Sink.Last!.FallbackDll!));
        // Capped at 4 min: the second build2 child dies 2 min after it listed, inside its 5 min probation.
        await h.AdvanceUntilAsync(() => h.Relay.ActivePid == oldPid, "back on the proven build1 child", cap: TimeSpan.FromMinutes(4));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        Assert.Equal("build2", h.Sink.Last!.BadBuild);
    }

    /// <summary>
    /// A (build1) proven, B (build2) on probation, C (build3) registered and still in its handshake
    /// when B dies: the fall-back revives A. The switch to C must then treat A -- the child serving
    /// NOW -- as the one replaced and the way back, not the dead B it saw before the handshake
    /// (review 2026-11-14, blocker 2: fallback_dll became the bad build and A was left running,
    /// undrained, never closed). C's handshake is HELD by its InitDelay on the fake clock, so B's
    /// death and A's revival happen inside it by construction, not by a race against 3s of wall time.
    /// </summary>
    private static async Task<(Harness H, InProcLauncher L, InProcChild A)> BDiesDuringCsHandshakeAsync(TimeSpan? cDiesAfterList)
    {
        var l = new InProcLauncher
        {
            Behavior = (_, build) => build == "build3"
                ? new FakeBehavior { InitDelay = TimeSpan.FromMinutes(1), DieAfterList = cDiesAfterList }
                : new FakeBehavior(),
        };
        var h = New(l, Probation);
        await h.InitializeAsync();
        var a = l.Launched.First();
        h.Register("build2");
        await h.AdvanceUntilAsync(() => Served(h, "build2"), "build2 served", cap: TimeSpan.FromSeconds(20));
        h.Register("build3");
        // Capped at 20s: C's 1 min InitDelay cannot run out, so its handshake is still in flight.
        await h.AdvanceUntilAsync(() => l.Launched.Count == 3, "build3 started, its handshake in flight", cap: TimeSpan.FromSeconds(20));
        l.Launched.ElementAt(1).Die();   // B dies young, on probation, while C is still handshaking
        // From the state HISTORY, not ActivePid: A may serve for only a moment before C's switch.
        await h.WaitUntilAsync(() => h.Sink.History().Any(s => s.ChildBuild == "build1" && s.BadBuild == "build2"),
            "A revived by B's probation fall-back");
        Assert.Null(SwitchToC(h));   // the clock has not moved since: C cannot have answered
        // Up to 2 min: C answers at 1 min, and A's probation as the way back (5 min) is still open.
        await h.AdvanceUntilAsync(() => SwitchToC(h) is not null, "the switch to build3", cap: TimeSpan.FromMinutes(2));
        var hist = h.Sink.History().ToList();
        Assert.True(hist.FindIndex(s => s.ChildBuild == "build1" && s.BadBuild == "build2") < hist.FindIndex(s => s.ChildBuild == "build3" && s.LastSwap is { Result: "ok", ToBuild: "build3" }),
            "A was revived before the switch to build3");
        return (h, l, a);
    }

    /// <summary>The state written by the switch to build3 (it may die right after: read the history).</summary>
    private static FrontState? SwitchToC(Harness h) =>
        h.Sink.History().FirstOrDefault(s => s.ChildBuild == "build3" && s.LastSwap is { Result: "ok", ToBuild: "build3" });

    [Fact]
    public async Task A_probation_death_during_the_next_handshake_keeps_the_REVIVED_child_as_the_way_back()
    {
        var (h, l, a) = await BDiesDuringCsHandshakeAsync(TimeSpan.FromMinutes(3));
        await using (h)
        {
            var sw = SwitchToC(h)!;
            Assert.Equal("build1", GatewayPointer.BuildOf(sw.FallbackDll));
            Assert.Equal("build1", sw.LastSwap!.FromBuild);
            // C dies on probation (3 min after it listed, inside 5): back to A itself -- not a
            // respawn of the dead B's build.
            await h.AdvanceUntilAsync(() => h.Relay.ActivePid == a.Pid && h.Sink.Last!.BadBuild == "build3", "back on A after C died",
                cap: TimeSpan.FromMinutes(4));
            Assert.Equal("echo:build1", await h.CallAsync("echo"));
            Assert.Equal(3, l.Launched.Count);
            Assert.DoesNotContain(l.Launched, c => c.Build == "build2" && !c.Exited.IsCompleted);
        }
    }

    [Fact]
    public async Task A_child_revived_during_the_next_handshake_is_drained_and_closed_after_that_probation_never_orphaned()
    {
        var (h, _, a) = await BDiesDuringCsHandshakeAsync(null);
        await using (h)
        {
            // The clock moved at most 2 min since C's handshake began; C's probation is 5 min.
            Assert.False(a.Exited.IsCompleted, "A is the way back while C's probation lasts");
            await h.AdvanceUntilAsync(() => a.Exited.IsCompleted, "A closed after C's probation", cap: TimeSpan.FromMinutes(20));
            await h.WaitUntilAsync(() => h.Relay.LiveChildren == 1, "only C left");
            await h.WaitUntilAsync(() => h.Sink.Last!.FallbackDll is null && h.Sink.Last.Draining == 0, "probation over, nothing draining");
            Assert.Equal("echo:build3", await h.CallAsync("echo"));
        }
    }

    [Fact]
    public async Task After_probation_the_old_child_is_closed_and_the_fallback_cleared()
    {
        var l = new InProcLauncher();
        await using var h = New(l, Probation);
        await h.InitializeAsync();
        var old = l.Launched.First();
        h.Register("build2");
        await h.AdvanceUntilAsync(() => Served(h, "build2"), "build2 served", cap: TimeSpan.FromMinutes(1));
        Assert.NotNull(h.Sink.Last!.FallbackDll);
        Assert.False(old.Exited.IsCompleted, "the old child is the way back while probation lasts");
        await h.AdvanceUntilAsync(() => old.Exited.IsCompleted, "old child closed after probation", cap: TimeSpan.FromMinutes(20));
        await h.WaitUntilAsync(() => h.Sink.Last!.FallbackDll is null, "fallback cleared");
        Assert.Null(h.Sink.Last!.BadBuild);
    }
}
