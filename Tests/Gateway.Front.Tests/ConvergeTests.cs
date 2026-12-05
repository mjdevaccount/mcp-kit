using System.Text.Json.Nodes;
using Microsoft.Extensions.Time.Testing;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// EVERY STATE IN WHICH NO CHILD SERVES (review 2026-11-14, third: blocker 1). A registration
/// refused for this session, then the proven old child died: every tick retried the refused build,
/// the proven one was never respawned, and the session had no tools until current.txt changed.
/// The rule each test pins: with no child, the front converges to the last PROVEN build whenever
/// one is on disk, and keeps retrying a refused registration only on its own backoff. A proven
/// build whose files are gone is its own RED reason in the state file, never a silent loop.
///
/// The states (one test each; the probation death with the old child gone is
/// ProbationTests.With_the_old_child_gone_a_probation_death_respawns_the_previous_DLL):
///   1. the first start failed (nothing proven yet)          -> the pointer's build, on backoff
///   2. the active child died of old age                       -> the proven build, at once
///   3. the active child died young                            -> the proven build, on backoff
///   4. a registration was refused, THEN the proven child died -> the proven build first
///   5. as 4, the proven child killed for a hung write         -> the proven build first
///   6. the pointer is unreadable and the child died           -> the proven build
///   7. the proven build's respawn itself fails                -> retried on backoff until it lands
///   8. the proven build's files are gone                      -> proven_missing, then a new registration
///   9. EVERY proven respawn fails, a refused registration is pending
///                                                             -> the two alternate on their own backoffs
///  10. the child died holding the session's unanswered initialize
///                                                             -> nothing spawned (session_init_failed)
///                                                                until the client sends a new initialize
///  11. the child died after initialize was answered, BEFORE notifications/initialized reached it
///                                                             -> the parked initialized goes to the respawn
///
/// States 3, 9 and 11 run on a FAKE CLOCK (a backoff passes only when the test moves it, never past
/// the cap it names); the others still run on real time.
/// </summary>
public class ConvergeTests
{
    private static Harness New(InProcLauncher l, Func<RelayOptions, RelayOptions>? tweak = null, Func<PointerReading>? pointer = null,
        FakeTimeProvider? clock = null) =>
        new(Harness.Fast(o => tweak is null ? o : tweak(o)), l, pointerOverride: pointer, clock: clock);

    /// <summary>
    /// The fake-clock tests' options: a handshake's InitTimeout is a window that must stay open
    /// while the clock is moved (an in-process child answers in REAL time), so it is longer than
    /// any cap below.
    /// </summary>
    private static Func<RelayOptions, RelayOptions> OnFakeClock(Func<RelayOptions, RelayOptions> tweak) =>
        o => tweak(o) with { InitTimeout = TimeSpan.FromHours(1) };

    private static string BuildOf(Harness h) => GatewayPointer.BuildOf(h.Relay.ActiveDll);

    private static int Launches(InProcLauncher l, string build) => l.Launched.Count(c => c.Build == build);

    /// <summary>A NEW child of <paramref name="build"/> (not <paramref name="dead"/>) serving.</summary>
    private static Task RespawnedAsync(Harness h, string build, int dead, TimeSpan? within = null) =>
        h.WaitUntilAsync(() => h.Relay.ActivePid is int p && p != dead && BuildOf(h) == build,
            "a new " + build + " child serving", within ?? TimeSpan.FromSeconds(10));

    [Fact]
    public async Task State1_the_first_start_failed_and_the_pointers_build_is_served_once_it_starts()
    {
        var l = new InProcLauncher { FailLaunch = n => n <= 2 };
        await using var h = New(l, o => o with { RetryBackoff = [TimeSpan.FromMilliseconds(200)] });
        await h.WaitServingAsync("build1");
        await h.InitializeAsync();
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task State2_a_proven_child_that_died_of_old_age_is_respawned_at_once()
    {
        var l = new InProcLauncher();
        await using var h = New(l, o => o with { CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromMinutes(5)] });
        await h.InitializeAsync();
        var first = l.Launched.First();
        first.Die();
        await RespawnedAsync(h, "build1", first.Pid, TimeSpan.FromSeconds(3));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task State3_a_proven_child_that_died_young_is_respawned_on_backoff()
    {
        var l = new InProcLauncher();
        await using var h = New(l, OnFakeClock(o => o with { RetryBackoff = [TimeSpan.FromMinutes(10)] }), clock: new FakeTimeProvider());
        await h.InitializeAsync();
        var first = l.Launched.First();
        first.Die();
        // Died young (inside the 30s CrashLoopWindow): NOT respawned until its backoff has run.
        await h.WaitUntilAsync(() => h.Log.Any(x => x.Contains("respawning after backoff")), "the young death backed off");
        await h.WatcherTicksAsync(5, cap: TimeSpan.FromMinutes(1));   // at most 1 min of the 10 min backoff
        Assert.Single(l.Launched);
        Assert.Null(h.Relay.ActivePid);
        await h.AdvanceUntilAsync(() => h.Relay.ActivePid is int p && p != first.Pid && BuildOf(h) == "build1", "a new build1 child serving",
            cap: TimeSpan.FromMinutes(20));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    /// <summary>THE BLOCKER: refused registration, then the proven child crashes.</summary>
    [Fact]
    public async Task State4_a_refused_registration_then_the_proven_child_crashing_respawns_the_PROVEN_build_first()
    {
        var l = new InProcLauncher { Behavior = (_, b) => b == "build2" ? new FakeBehavior { FailInit = true } : new FakeBehavior() };
        await using var h = New(l, o => o with { CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromMilliseconds(400)] });
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => h.Log.Any(x => x.Contains("still serving build1")), "build2 refused, build1 still serving");
        var first = l.Launched.First();
        first.Die();
        await RespawnedAsync(h, "build1", first.Pid, TimeSpan.FromSeconds(5));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        // The refused registration is still retried -- on its backoff, behind a serving child.
        var tried = Launches(l, "build2");
        await h.WaitUntilAsync(() => Launches(l, "build2") > tried, "build2 retried after the respawn");
        Assert.Equal("build1", BuildOf(h));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task State5_a_refused_registration_then_the_proven_child_killed_for_a_hung_write_respawns_the_PROVEN_build()
    {
        // build1's FIRST child takes initialize + initialized and then stops reading its input.
        var l = new InProcLauncher
        {
            Behavior = (n, b) => b == "build2" ? new FakeBehavior { FailInit = true } : n == 1 ? new FakeBehavior { StallWritesAfter = 2 } : new FakeBehavior(),
        };
        await using var h = New(l, o => o with
        {
            CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromMilliseconds(400)], ChildWriteTimeout = TimeSpan.FromMilliseconds(500),
        });
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => h.Log.Any(x => x.Contains("still serving build1")), "build2 refused, build1 still serving");
        var first = l.Launched.First();
        var lost = Harness.NewId();
        await h.SendAsync(Harness.Call(lost, "echo"));
        Assert.Contains("stopped reading its input", (string?)(await h.ResponseAsync(lost))["error"]?["message"]);
        await RespawnedAsync(h, "build1", first.Pid, TimeSpan.FromSeconds(5));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task State6_with_the_pointer_unreadable_a_dead_child_is_respawned_from_the_proven_build()
    {
        var l = new InProcLauncher();
        var broken = false;
        Harness? hh = null;
        var real = () => new GatewayPointer(hh!.PointerPath).Read();
        await using var h = New(l, o => o with { CrashLoopWindow = TimeSpan.Zero },
            () => Volatile.Read(ref broken) ? new PointerReading(null, default, "pointer unreadable: test") : real());
        hh = h;
        await h.InitializeAsync();
        Volatile.Write(ref broken, true);
        var first = l.Launched.First();
        first.Die();
        await RespawnedAsync(h, "build1", first.Pid, TimeSpan.FromSeconds(5));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task State7_a_failing_respawn_of_the_proven_build_is_retried_on_backoff_and_lands_despite_a_refused_registration()
    {
        // Launch 1 = build1, 2 = build2 (refused), 3 and 4 = build1's respawns that fail to start.
        var l = new InProcLauncher
        {
            Behavior = (_, b) => b == "build2" ? new FakeBehavior { FailInit = true } : new FakeBehavior(),
        };
        var failing = 0;
        l.FailLaunch = _ => Interlocked.Decrement(ref failing) >= 0;
        await using var h = New(l, o => o with { CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromMilliseconds(300)] });
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => h.Log.Any(x => x.Contains("still serving build1")), "build2 refused");
        var first = l.Launched.First();
        Volatile.Write(ref failing, 2);
        first.Die();
        await RespawnedAsync(h, "build1", first.Pid, TimeSpan.FromSeconds(10));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task State8_a_proven_build_whose_files_are_gone_is_RED_in_the_state_file_and_a_new_registration_still_lands()
    {
        var l = new InProcLauncher { Behavior = (_, b) => b == "build2" ? new FakeBehavior { FailInit = true } : new FakeBehavior() };
        await using var h = New(l, o => o with { CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromMilliseconds(300)] });
        await h.InitializeAsync();
        var proven = h.Relay.ActiveDll!;
        h.Register("build2");
        await h.WaitUntilAsync(() => h.Log.Any(x => x.Contains("still serving build1")), "build2 refused");
        File.Delete(proven);   // register.ps1's prune, a hand delete: the way back is gone from disk
        var first = l.Launched.First();
        first.Die();
        await h.WaitUntilAsync(() => h.Sink.Last?.ProvenMissing == proven, "proven_missing names the gone build");
        Assert.Contains(h.Log, x => x.Contains("is gone from disk"));
        await Task.Delay(600, TestContext.Current.CancellationToken);
        Assert.Equal(1, Launches(l, "build1"));   // never launched from files that are not there
        Assert.Null(h.Relay.ActivePid);

        h.Register("build3");
        await h.WaitServingAsync("build3");
        Assert.Equal("echo:build3", await h.CallAsync("echo"));
        await h.WaitUntilAsync(() => h.Sink.Last?.ProvenMissing is null, "proven_missing cleared once a build serves");
    }

    [Fact]
    public async Task State9_with_every_proven_respawn_failing_the_refused_registration_is_retried_on_its_own_backoff_and_lands()
    {
        // build1 serves (launch 1); every later build1 child fails its handshake. build2 is refused
        // the first time only -- a registration that would serve if it were ever tried again.
        var build2Launches = 0;
        var l = new InProcLauncher
        {
            Behavior = (n, b) => b == "build2"
                ? new FakeBehavior { FailInit = Interlocked.Increment(ref build2Launches) == 1 }
                : new FakeBehavior { FailInit = n > 1 },
        };
        await using var h = New(l, OnFakeClock(o => o with { CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromSeconds(30)] }), clock: new FakeTimeProvider());
        await h.InitializeAsync();
        h.Register("build2");
        await h.AdvanceUntilAsync(() => h.Log.Any(x => x.Contains("still serving build1")), "build2 refused", cap: TimeSpan.FromSeconds(10));
        l.Launched.First().Die();
        // Each refusal backs ITS lane off 30s on the fake clock; the two lanes alternate and build2 lands.
        await h.AdvanceUntilAsync(() => BuildOf(h) == "build2", "build2 serving", cap: TimeSpan.FromMinutes(10));
        Assert.True(Launches(l, "build1") >= 2, "the proven build was tried first");
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
    }

    /// <summary>
    /// CI run 43766942733 (State3 timed out with the respawned child holding only the replayed
    /// initialize): the client's notifications/initialized arrived while NO child served, so it was
    /// PARKED -- and the respawn's handshake waited for the session to send it, while parked messages
    /// are flushed only after a switch. Every respawn waited out InitTimeout and failed, forever.
    /// Forced here in that order: the death is handled before the notification is sent.
    /// </summary>
    [Fact]
    public async Task State11_notifications_initialized_PARKED_while_no_child_serves_reaches_the_respawned_child()
    {
        var l = new InProcLauncher();
        await using var h = New(l, OnFakeClock(o => o with { RetryBackoff = [TimeSpan.FromSeconds(30)] }), clock: new FakeTimeProvider());
        await h.InitializeRequestOnlyAsync();
        var first = l.Launched.First();
        first.Die();
        await h.WaitUntilAsync(() => h.Log.Any(x => x.Contains("respawning after backoff")) && h.Relay.ActivePid is null, "the death handled, no child");
        h.SendInitialized();
        // A ping with no child is answered by the front, in arrival order: the notification before it is parked.
        h.Send(Harness.Request(2, "ping"));
        await h.ResponseAsync(2);
        Assert.Single(first.Seen);   // the dead child never got it

        // A respawn waiting for the parked notification would sit in its handshake until InitTimeout
        // (1 hour here, past the cap) and never serve.
        await h.AdvanceUntilAsync(() => h.Relay.ActivePid is int p && p != first.Pid, "the respawned child serving", cap: TimeSpan.FromMinutes(1));
        var second = l.Launched.Last();
        Assert.Equal(1, second.Seen.Count(x => x.Contains("\"notifications/initialized\"")));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        Assert.Equal(1, h.Sink.Last!.SwapsOk);
    }

    [Fact]
    public async Task State10_a_child_that_died_holding_the_sessions_unanswered_initialize_is_not_respawned_until_a_new_initialize()
    {
        // build1's FIRST child takes the client's initialize and dies before answering it.
        var l = new InProcLauncher { Behavior = (n, _) => n == 1 ? new FakeBehavior { InitDelay = TimeSpan.FromSeconds(30) } : new FakeBehavior() };
        await using var h = New(l, o => o with { CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromMilliseconds(100)] });
        await h.WaitUntilAsync(() => h.Relay.ActivePid is not null, "build1 started");
        var first = l.Launched.First();
        h.Send(Harness.Request(1, "initialize", new JsonObject
        {
            ["protocolVersion"] = "2025-06-18", ["capabilities"] = new JsonObject(), ["clientInfo"] = new JsonObject { ["name"] = "test", ["version"] = "0" },
        }));
        await h.WaitUntilAsync(() => first.Seen.Any(x => x.Contains("\"initialize\"")), "the initialize reached build1");
        first.Die();
        Assert.NotNull((await h.ResponseAsync(1))["error"]);   // the client's handshake failed
        await h.WaitUntilAsync(() => h.Sink.Last?.SessionInitFailed is not null, "session_init_failed says why no child runs");
        await Task.Delay(1500, TestContext.Current.CancellationToken);   // fifteen respawn backoffs: none may be spent replaying a dead handshake
        Assert.Single(l.Launched);
        Assert.Null(h.Relay.ActivePid);

        // The client starts over: a child is spawned for the NEW initialize and the session works.
        h.Send(Harness.Request(2, "initialize", new JsonObject
        {
            ["protocolVersion"] = "2025-06-18", ["capabilities"] = new JsonObject(), ["clientInfo"] = new JsonObject { ["name"] = "test", ["version"] = "0" },
        }));
        Assert.NotNull((await h.ResponseAsync(2, TimeSpan.FromSeconds(10)))["result"]);
        h.SendInitialized();
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        await h.WaitUntilAsync(() => h.Sink.Last?.SessionInitFailed is null, "session_init_failed cleared");
    }

    /// <summary>
    /// A POINTER THE FRONT CANNOT READ is never silent (review, 2026-12-05): every failed read
    /// is counted, a run of them is dated in the state file (the census pages an old one), the log
    /// says it once, and a good read ends the run. It used to look exactly like "nothing changed".
    /// </summary>
    [Fact]
    public async Task A_pointer_the_watcher_cannot_read_is_counted_and_dated_in_the_state_file_until_it_reads()
    {
        var l = new InProcLauncher();
        var broken = true;
        string? path = null;
        await using var h = New(l, pointer: () => Volatile.Read(ref broken)
            ? new PointerReading(null, default, "pointer unreadable: held by a test")
            : new GatewayPointer(Volatile.Read(ref path)).Read());
        path = h.PointerPath;
        await h.WaitServingAsync("build1");   // the fallback DLL: the pointer has never read
        await h.WaitUntilAsync(() => h.Sink.Last is { PointerUnreadableSince: not null, PointerReadErrors: >= 3 },
            "three failed reads counted, the run dated");
        Assert.Equal("pointer unreadable: held by a test", h.Sink.Last!.PointerLastError);
        Assert.Single(h.Log, x => x.Contains("pointer read failed (pointer unreadable: held by a test)"));

        Volatile.Write(ref broken, false);
        await h.WaitUntilAsync(() => h.Sink.Last is { PointerUnreadableSince: null }, "a good read ends the run");
        var after = h.Sink.Last!;
        Assert.True(after.PointerReadErrors >= 3, "the count is history, kept after the recovery");
        Assert.Equal("pointer unreadable: held by a test", after.PointerLastError);
        Assert.Single(h.Log, x => x.Contains("pointer readable again"));
    }

    /// <summary>
    /// A front with NO pointer (no Gateway/bin above it) has nothing to read: not a failed read, so
    /// no count that grows forever and no run of failures the census could page.
    /// </summary>
    [Fact]
    public async Task A_front_with_no_pointer_is_not_a_run_of_failed_reads()
    {
        var l = new InProcLauncher();
        await using var h = New(l, pointer: new GatewayPointer(null).Read);
        await h.WaitServingAsync("build1");
        await h.WaitUntilAsync(() => h.Sink.History().Count(s => s.WatcherTick is not null) >= 3, "three heartbeats written");
        var last = h.Sink.Last!;
        Assert.Equal(0, last.PointerReadErrors);
        Assert.Null(last.PointerUnreadableSince);
    }
}
