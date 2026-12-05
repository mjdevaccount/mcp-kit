using System.Diagnostics;
using System.Text.Json.Nodes;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// One child's trouble never holds another's traffic, and no child sees the session before its
/// handshake (review 2026-11-14, third: findings 5 and 6).
/// </summary>
public class IsolationTests
{
    /// <summary>Blocks inside Write while armed: a state file on a stalled disk.</summary>
    private sealed class StallingSink : IFrontStateSink
    {
        public readonly ManualResetEventSlim Release = new(true);
        public readonly ManualResetEventSlim Entered = new(false);
        public readonly MemorySink Inner = new();

        public void Write(FrontState state)
        {
            if (!Release.IsSet)
            {
                Entered.Set();
                Release.Wait();
            }
            Inner.Write(state);
        }

        public void Remove() { }
    }

    [Fact]
    public async Task A_cancel_to_a_hung_DRAINING_child_does_not_hold_calls_to_the_active_one()
    {
        // build1 takes initialize, initialized and one slow call, then stops reading its input.
        var l = new InProcLauncher { Behavior = (n, _) => n == 1 ? new FakeBehavior { StallWritesAfter = 3 } : new FakeBehavior() };
        await using var h = new Harness(Harness.Fast(o => o with { ChildWriteTimeout = TimeSpan.FromSeconds(3), DrainTimeout = TimeSpan.FromSeconds(30) }), l);
        await h.InitializeAsync();
        var old = l.Launched.First();
        var slow = Harness.NewId();
        h.Send(Harness.Call(slow, "slow", new JsonObject { ["ms"] = 20000 }));
        await h.WaitUntilAsync(() => old.Seen.Count == 3, "the slow call reached build1");
        h.Register("build2");
        await h.WaitServingAsync("build2");

        h.Send(Harness.Cancel(slow));   // goes to build1, whose stdin no longer takes anything
        var sw = Stopwatch.StartNew();
        Assert.Equal("echo:build2", await h.CallAsync("echo", timeout: TimeSpan.FromSeconds(10)));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(1.5), "a call to the ACTIVE child waited " + sw.Elapsed + " behind a write to a draining one" + h.Diagnose());
        // The hung draining child is still dealt with: killed on its own write timeout. The call
        // was CANCELLED, so (MCP) it gets no answer at all -- released after the cancel grace.
        await old.Exited.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        Assert.Contains(h.Log, x => x.Contains("did not take a write"));
        Assert.DoesNotContain(h.All(), m => Harness.IsResponse(m, slow));
    }

    /// <summary>
    /// The write timeout counts only time IN THE PIPE (finding 4): two cancels queued to a slow but
    /// MOVING draining child (each write 0.7s, timeout 1s) -- the second waited 0.7s for its turn
    /// and ran 0.7s, 1.4s after it was queued. A clock started at the queue killed a healthy child.
    /// </summary>
    [Fact]
    public async Task A_write_queued_behind_a_slow_but_moving_one_is_not_a_hang()
    {
        var l = new InProcLauncher
        {
            Behavior = (n, _) => n == 1 ? new FakeBehavior { WriteDelay = TimeSpan.FromMilliseconds(700), WriteDelayAfter = 4 } : new FakeBehavior(),
        };
        await using var h = new Harness(Harness.Fast(o => o with { ChildWriteTimeout = TimeSpan.FromSeconds(1), CancelGrace = TimeSpan.FromSeconds(5) }), l);
        await h.InitializeAsync();
        var old = l.Launched.First();
        int a = Harness.NewId(), b = Harness.NewId();
        h.Send(Harness.Call(a, "slow", new JsonObject { ["ms"] = 20000 }));
        h.Send(Harness.Call(b, "slow", new JsonObject { ["ms"] = 20000 }));
        await h.WaitUntilAsync(() => old.Seen.Count == 4, "both slow calls reached build1");
        h.Register("build2");
        await h.WaitServingAsync("build2");
        h.Send(Harness.Cancel(a));
        h.Send(Harness.Cancel(b));
        await h.WaitUntilAsync(() => old.Seen.Count(x => x.Contains("notifications/cancelled")) == 2, "both cancels reached build1", TimeSpan.FromSeconds(10));
        Assert.False(old.Exited.IsCompleted, "a healthy, slow child was killed" + h.Diagnose());
        Assert.DoesNotContain(h.Log, x => x.Contains("did not take a write"));
    }

    [Fact]
    public async Task A_child_receives_nothing_before_its_handshake_a_roots_change_during_it_included()
    {
        var l = new InProcLauncher { Behavior = (_, b) => b == "build2" ? new FakeBehavior { InitDelay = TimeSpan.FromSeconds(1) } : new FakeBehavior() };
        await using var h = new Harness(Harness.Fast(), l);
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => l.Launched.Count == 2, "build2 started, handshake in flight");
        h.Send(new JsonObject { ["jsonrpc"] = "2.0", ["method"] = "notifications/roots/list_changed" });
        await h.WaitServingAsync("build2");
        // Nothing but the handshake (initialize, initialized, the tools/list probe) before the switch.
        var seen = l.Launched.ElementAt(1).Seen.Select(x => (string?)JsonNode.Parse(x)!["method"]).ToList();
        var probe = seen.IndexOf("tools/list");
        Assert.True(probe >= 0, "the probe ran");
        Assert.Equal(["initialize", "notifications/initialized"], seen.Take(probe));
        // The child already serving got it.
        await h.WaitUntilAsync(() => l.Launched.First().Seen.Any(x => x.Contains("roots/list_changed")), "build1 told of the roots change");
    }

    [Fact]
    public async Task A_swap_between_the_clients_initialize_and_initialized_still_proves_the_new_build_lists_tools()
    {
        var l = new InProcLauncher { Behavior = (_, b) => b == "build2" ? new FakeBehavior { NoTools = true } : new FakeBehavior() };
        await using var h = new Harness(Harness.Fast(o => o with { RetryBackoff = [TimeSpan.FromMinutes(5)] }), l);
        await h.InitializeRequestOnlyAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => l.Launched.Count == 2 && l.Launched.ElementAt(1).Seen.Any(x => x.Contains("\"initialize\"")), "build2's handshake started");
        await Task.Delay(500, TestContext.Current.CancellationToken);   // the window: initialize answered, the session not yet initialized
        h.SendInitialized();
        await h.WaitUntilAsync(() => h.Sink.Last?.LastSwap?.Result == "failed", "build2 refused");
        Assert.Contains("listed no tools", h.Sink.Last!.LastSwap!.Error);
        Assert.Equal("build1", GatewayPointer.BuildOf(h.Relay.ActiveDll));
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        Assert.Equal(0, h.ListChangedCount());
    }

    [Fact]
    public async Task A_good_build_registered_in_that_window_lands_after_initialized_with_its_probe()
    {
        var l = new InProcLauncher();
        await using var h = new Harness(Harness.Fast(), l);
        await h.InitializeRequestOnlyAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => l.Launched.Count == 2 && l.Launched.ElementAt(1).Seen.Any(x => x.Contains("\"initialize\"")), "build2's handshake started");
        await Task.Delay(300, TestContext.Current.CancellationToken);
        h.SendInitialized();
        await h.WaitServingAsync("build2");
        Assert.Contains(l.Launched.ElementAt(1).Seen, x => x.Contains("tools/list"));
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
    }

    [Fact]
    public async Task A_state_write_stalled_on_disk_holds_no_routing_and_no_lock()
    {
        var sink = new StallingSink();
        await using var h = new Harness(Harness.Fast(), new InProcLauncher(), sink);
        await h.InitializeAsync();
        sink.Release.Reset();
        try
        {
            Assert.True(await Task.Run(() => sink.Entered.Wait(TimeSpan.FromSeconds(5))), "a state write started (the heartbeat)");
            var probe = Task.Run(() => h.Relay.ActivePid);
            Assert.Same(probe, await Task.WhenAny(probe, Task.Delay(1000, TestContext.Current.CancellationToken)));
            Assert.Equal("echo:build1", await h.CallAsync("echo", timeout: TimeSpan.FromSeconds(3)));
        }
        finally { sink.Release.Set(); }
        // Ordered: the writes land oldest first (watcher_tick never goes backwards).
        await h.WaitUntilAsync(() => sink.Inner.Writes.Count > 3, "writes resumed");
        var ticks = sink.Inner.History().Select(s => s.WatcherTick ?? DateTime.MinValue).ToList();
        Assert.Equal(ticks.OrderBy(t => t), ticks);
    }
}
