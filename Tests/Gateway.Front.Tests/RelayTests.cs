using System.Diagnostics;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Time.Testing;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// The swap and respawn LOGIC with in-process children: deterministic, so a timing assertion is
/// about the relay's clock, never about how fast this machine starts a dotnet host.
/// </summary>
public class RelayTests
{
    private static Harness New(Func<int, string, FakeBehavior>? behavior = null, Func<RelayOptions, RelayOptions>? opts = null,
        FakeTimeProvider? clock = null)
    {
        var l = new InProcLauncher();
        if (behavior is not null) l.Behavior = behavior;
        return new Harness(Harness.Fast(opts), l, clock: clock);
    }

    [Fact]
    public async Task A_new_registration_is_served_announced_with_list_changed_and_the_old_child_retired()
    {
        await using var h = New();
        await h.InitializeAsync();
        var first = h.Relay.ActivePid;
        h.Register("build2");
        await h.WaitServingAsync("build2");
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
        Assert.NotEqual(first, h.Relay.ActivePid);
        await h.WaitForAsync(m => (string?)m["method"] == "notifications/tools/list_changed", what: "tools/list_changed");
        var last = h.Sink.Last!;
        Assert.Equal(("ok", "build1", "build2"), (last.LastSwap!.Result, last.LastSwap.FromBuild, last.LastSwap.ToBuild));
        Assert.Equal(0, last.ConsecutiveFailures);
        await h.WaitUntilAsync(() => h.Relay.LiveChildren == 1, "old child retired");
        Assert.Equal([SpawnKind.Start, SpawnKind.Registered], h.Kinds.ToArray());
    }

    [Theory]
    [InlineData("fail-init", "refused initialize")]
    [InlineData("proto", "protocol")]
    [InlineData("no-tools", "listed no tools")]
    [InlineData("die-after-init", "exited")]
    public async Task A_bad_new_build_is_refused_BEFORE_the_switch_and_the_old_one_keeps_serving(string how, string error)
    {
        await using var h = New((n, _) => n == 1 ? new FakeBehavior() : how switch
        {
            "fail-init" => new FakeBehavior { FailInit = true },
            "proto" => new FakeBehavior { Proto = "2099-01-01" },
            "no-tools" => new FakeBehavior { NoTools = true },
            _ => new FakeBehavior { DieAfterInit = true },
        }, o => o with { PollInterval = o.PollInterval, InitTimeout = o.InitTimeout, RetryBackoff = [TimeSpan.FromMinutes(5)], ProbationWindow = o.ProbationWindow });
        await h.InitializeAsync();
        var oldPid = h.Relay.ActivePid;
        h.Register("build2");
        await h.WaitUntilAsync(() => h.Sink.Last?.LastSwap?.Result == "failed", "failed swap recorded");
        Assert.Contains(error, h.Sink.Last!.LastSwap!.Error);
        Assert.Equal(oldPid, h.Relay.ActivePid);
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        Assert.Equal("build1", h.Sink.Last!.ChildBuild);
        await h.WaitUntilAsync(() => h.Relay.LiveChildren == 1, "failed child retired");
        Assert.Equal(0, h.ListChangedCount());
    }

    [Fact]
    public async Task A_new_build_that_never_answers_initialize_times_out_and_the_old_one_keeps_serving()
    {
        await using var h = New((n, _) => new FakeBehavior { HangInit = n > 1 },
            o => o with { PollInterval = o.PollInterval, InitTimeout = TimeSpan.FromMilliseconds(300), ExitGrace = TimeSpan.FromMilliseconds(300), RetryBackoff = [TimeSpan.FromMinutes(5)] });
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => h.Sink.Last?.LastSwap?.Result == "failed", "timed-out swap recorded");
        Assert.Contains("did not answer initialize", h.Sink.Last!.LastSwap!.Error);
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task A_failed_swap_is_retried_on_backoff_and_lands()
    {
        await using var h = New((n, _) => new FakeBehavior { FailInit = n == 2 });
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitServingAsync("build2");
        var s = h.Sink.Last!;
        Assert.Equal((1, 0), (s.SwapsFailed, s.ConsecutiveFailures));
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task A_child_that_keeps_dying_young_is_respawned_on_an_escalating_backoff()
    {
        await using var h = New(opts: o => o with
        {
            PollInterval = o.PollInterval, InitTimeout = o.InitTimeout, NoChildWait = o.NoChildWait,
            RetryBackoff = [TimeSpan.FromMilliseconds(600), TimeSpan.FromMilliseconds(1200)],
        });
        await h.InitializeAsync();
        for (var n = 1; n <= 2; n++)
        {
            var sw = Stopwatch.StartNew();
            var crash = Harness.NewId();
            await h.SendAsync(Harness.Call(crash, "crash"));
            await h.ResponseAsync(crash);
            Assert.Equal("echo:build1", await h.CallAsync("echo"));
            // Died within CrashLoopWindow (30s): respawn n waits backoff[n-1]; the streak survives
            // the respawn so the census sees it. A lower bound only: never flaky under load.
            Assert.True(sw.Elapsed >= TimeSpan.FromMilliseconds(600 * n - 50), "respawn " + n + " after " + sw.Elapsed);
            Assert.Equal(n, h.Sink.Last!.ConsecutiveFailures);
        }
        Assert.Equal([SpawnKind.Start, SpawnKind.Respawn, SpawnKind.Respawn], h.Kinds.ToArray());
    }

    [Fact]
    public async Task A_child_that_ran_past_the_crash_window_is_respawned_at_once()
    {
        await using var h = New(opts: o => o with
        {
            PollInterval = o.PollInterval, InitTimeout = o.InitTimeout, CrashLoopWindow = TimeSpan.Zero, RetryBackoff = [TimeSpan.FromMinutes(5)],
        });
        await h.InitializeAsync();
        var crash = Harness.NewId();
        await h.SendAsync(Harness.Call(crash, "crash"));
        await h.ResponseAsync(crash);
        Assert.Equal("echo:build1", await h.CallAsync("echo", timeout: TimeSpan.FromSeconds(10)));
        Assert.Equal(0, h.Sink.Last!.ConsecutiveFailures);
    }

    /// <summary>
    /// FAKE CLOCK, and the old child's answer is HELD by the test: it is released only after the
    /// drain-timeout error went out, and the clock does not move again, so the exit grace (10 min)
    /// is still open when it arrives. "After the drain, inside the grace" is then the order by
    /// construction -- the wall-clock version raced a 1.5s call against a 0.5s drain from a swap
    /// that a loaded runner could start a second late.
    /// </summary>
    [Fact]
    public async Task A_request_past_the_drain_timeout_gets_an_error_never_silence_and_never_two_answers()
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        await using var h = New(behavior: (_, b) => b == "build1" ? new FakeBehavior { Hold = release.Task } : new FakeBehavior(),
            opts: o => o with { DrainTimeout = TimeSpan.FromSeconds(30), ExitGrace = TimeSpan.FromMinutes(10), InitTimeout = TimeSpan.FromHours(1) },
            clock: new FakeTimeProvider());
        await h.InitializeAsync();
        var heldId = Harness.NewId();
        await h.SendAsync(Harness.Call(heldId, "held"));
        await h.WaitUntilAsync(() => h.InProc!.Launched.First().Seen.Any(x => x.Contains("\"held\"")), "the call reached build1");
        h.Register("build2");
        // Capped at 2 min: past the 30s drain timeout, far inside the 10 min exit grace (and the 1 h
        // InitTimeout of build2's handshake, which answers in real time while the clock moves).
        await h.AdvanceUntilAsync(() => h.All().Any(m => Harness.IsResponse(m, heldId)), "the drain-timeout error", cap: TimeSpan.FromMinutes(2));
        var resp = h.All().Single(m => Harness.IsResponse(m, heldId));
        Assert.Contains("swapped builds", (string?)resp["error"]?["message"]);
        // The old child finishes its in-hand work on stdin EOF, inside its grace: a late REAL answer.
        release.SetResult();
        await h.WaitUntilAsync(() => h.Log.Any(l => l.Contains("dropped a response for id " + heldId)), "late answer dropped");
        Assert.Single(h.All(), m => Harness.IsResponse(m, heldId));
        Assert.Equal(1, h.Sink.Last!.AbandonedRequests);
    }

    [Fact]
    public async Task Child_requests_get_unique_ids_answers_find_their_way_back_and_child_cancels_carry_the_rewritten_id()
    {
        await using var h = New();
        await h.InitializeAsync();
        var askId = Harness.NewId();
        await h.SendAsync(Harness.Call(askId, "ask"));
        var ask = await h.WaitForAsync(m => (string?)m["method"] == "roots/list", what: "roots/list from child");
        var frontId = (string?)ask["id"];
        Assert.StartsWith("gwf-", frontId);
        await h.SendAsync(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = frontId, ["result"] = new JsonObject { ["roots"] = new JsonArray() } });
        Assert.Equal("asked:build1:[]", Harness.TextOf(await h.ResponseAsync(askId)));

        var cid = Harness.NewId();
        await h.SendAsync(Harness.Call(cid, "ask-then-cancel"));
        await h.ResponseAsync(cid);
        var asks = h.All().Where(m => (string?)m["method"] == "roots/list").Select(m => (string?)m["id"]).ToList();
        var cancel = await h.WaitForAsync(m => (string?)m["method"] == "notifications/cancelled", what: "child cancel");
        Assert.Equal(asks[^1], (string?)cancel["params"]!["requestId"]);
    }

    [Fact]
    public async Task The_initialize_response_declares_tools_listChanged_so_the_swap_announcement_is_honoured()
    {
        await using var h = New();
        await h.InitializeAsync();
        var init = await h.ResponseAsync(1);
        Assert.True((bool?)init["result"]!["capabilities"]!["tools"]!["listChanged"]);
    }

    [Fact]
    public async Task A_capability_or_instructions_drift_on_swap_is_recorded_not_hidden()
    {
        await using var h = New((n, _) => new FakeBehavior { Instructions = n == 1 ? "v1" : "v2" });
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitServingAsync("build2");
        await h.WaitUntilAsync(() => h.Sink.Last?.CapabilitiesChanged is not null, "drift recorded");
        Assert.Equal(["instructions"], h.Sink.Last!.CapabilitiesChanged);

        h.Register("build3");   // an identical answer to the session's own clears it
        await h.WaitServingAsync("build3");
        h.InProc!.Behavior = (_, _) => new FakeBehavior { Instructions = "v1" };
        h.Register("build4");
        await h.WaitServingAsync("build4");
        await h.WaitUntilAsync(() => h.Sink.Last?.CapabilitiesChanged is null, "drift cleared");
    }

    [Fact]
    public async Task The_env_factory_throwing_is_a_failed_swap_and_the_watcher_keeps_working()
    {
        await using var h = New();
        await h.InitializeAsync();
        var calls = 0;
        h.EnvOverride = k =>
        {
            if (Interlocked.Increment(ref calls) == 1) throw new InvalidOperationException("env exploded");
            return (new Dictionary<string, string>(), new EnvReport([], [], [], []));
        };
        h.Register("build2");
        await h.WaitServingAsync("build2");
        Assert.Equal(1, h.Sink.Last!.SwapsFailed);
        Assert.NotNull(h.Sink.Last!.WatcherTick);
    }

    [Fact]
    public async Task An_unexpected_exception_in_a_watcher_tick_is_counted_and_the_watcher_keeps_swapping()
    {
        // Not the swap's own catch (a failed swap): an exception NOTHING in a tick is known to
        // throw, which only WatchAsync's catch-all stands between and every future swap.
        await using var h = New();
        await h.InitializeAsync();
        var thrown = 0;
        h.Relay.TickHook = () =>
        {
            if (Interlocked.Increment(ref thrown) == 1) throw new InvalidCastException("tick exploded");
        };
        await h.WaitUntilAsync(() => h.Sink.Last?.WatcherErrors == 1, "the watcher error counted");
        Assert.Equal("InvalidCastException: tick exploded", h.Sink.Last!.WatcherLastError);
        h.Register("build2");
        await h.WaitServingAsync("build2");
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
        Assert.Equal(1, h.Sink.Last!.WatcherErrors);
    }

    [Fact]
    public async Task The_watcher_heartbeat_ADVANCES_while_it_runs_and_STOPS_when_the_watcher_is_stuck()
    {
        // The census judges a front by the age of watcher_tick: the tick must move while the watcher
        // works, and must NOT move while it is wedged -- a heartbeat written by anything but the
        // watcher's own loop would hide exactly the stall it exists to show.
        //
        // FAKE CLOCK, and the stall is an EVENT: the hook says when the watcher is blocked in it, so
        // "stuck" is read after the blocked tick's own heartbeat was written, never after a guess
        // at how long a loaded runner needs to get there (the wall-clock version read it 300ms in).
        using var gate = new ManualResetEventSlim(true);
        using var blocked = new ManualResetEventSlim(false);
        var l = new InProcLauncher();
        await using var h = new Harness(Harness.Fast(), l, clock: new FakeTimeProvider());
        h.Relay.TickHook = () =>
        {
            if (gate.Wait(0)) return;
            blocked.Set();
            gate.Wait();
        };
        await h.InitializeAsync();
        var cap = TimeSpan.FromSeconds(30);
        await h.AdvanceUntilAsync(() => h.Sink.Last?.WatcherTick is not null, "a first heartbeat", cap);
        var t0 = h.Sink.Last!.WatcherTick;
        await h.AdvanceUntilAsync(() => h.Sink.Last!.WatcherTick > t0, "the heartbeat advances", cap);

        gate.Reset();   // the next tick blocks inside the watcher
        await h.AdvanceUntilAsync(() => blocked.IsSet, "the watcher blocked in a tick", cap);
        var stuckAt = h.Sink.Last!.WatcherTick;
        for (var i = 0; i < 8; i++) h.Clock!.Advance(h.Options.Heartbeat);   // 8 heartbeats' worth
        await Task.Delay(800, TestContext.Current.CancellationToken);   // what those timers started gets time to run (it must write nothing)
        Assert.Equal(stuckAt, h.Sink.Last!.WatcherTick);
        Assert.Equal(stuckAt, h.Sink.History().Max(s => s.WatcherTick));

        gate.Set();
        await h.AdvanceUntilAsync(() => h.Sink.Last!.WatcherTick > stuckAt, "the heartbeat resumes", cap);
    }

    [Fact]
    public async Task Notifications_initialized_sent_DURING_a_swap_handshake_reaches_the_new_child_before_it_serves()
    {
        // The session's initialized arrives while build2 is still answering the replayed
        // initialize: it reaches only build1, the one serving. build2 must still be told -- and
        // still list its tools -- before it serves the session.
        var l = new InProcLauncher { Behavior = (_, build) => build == "build2" ? new FakeBehavior { InitDelay = TimeSpan.FromMilliseconds(800) } : new FakeBehavior() };
        await using var h = new Harness(Harness.Fast(), l);
        await h.SendAsync(Harness.Request(1, "initialize", new JsonObject
        {
            ["protocolVersion"] = "2025-06-18", ["capabilities"] = new JsonObject(),
            ["clientInfo"] = new JsonObject { ["name"] = "test", ["version"] = "0" },
        }));
        await h.ResponseAsync(1);
        h.Register("build2");
        await h.WaitUntilAsync(() => l.Launched.Count == 2, "build2's handshake in flight");
        await h.SendAsync(new JsonObject { ["jsonrpc"] = "2.0", ["method"] = "notifications/initialized" });
        await h.WaitServingAsync("build2");
        var seen = l.Launched.ElementAt(1).Seen.Select(s => (string?)JsonNode.Parse(s)!["method"]).ToList();
        Assert.Equal(["initialize", "notifications/initialized", "tools/list"], seen.Take(3));
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task Session_close_does_not_wait_for_an_Exited_event_a_disposed_child_never_raises()
    {
        await using var h = New((_, _) => new FakeBehavior { ExitedLostOnDispose = true },
            o => o with { ExitGrace = TimeSpan.FromSeconds(20) });
        await h.InitializeAsync();
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        var sw = Stopwatch.StartNew();
        Assert.Equal(0, await h.CloseClientAsync(TimeSpan.FromSeconds(60)));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(5), "session close took " + sw.Elapsed + " (grace is 20s)");
    }

    [Fact]
    public async Task A_state_sink_that_throws_never_reaches_the_session()
    {
        var sink = new ThrowingSink();
        await using var h = new Harness(Harness.Fast(), new InProcLauncher(), sink);
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitServingAsync("build2");
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
        Assert.True(sink.Attempts > 0);
        Assert.Equal(0, await h.CloseClientAsync());
    }
}
