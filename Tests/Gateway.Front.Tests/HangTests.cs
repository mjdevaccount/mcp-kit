using System.Diagnostics;
using System.Text.Json.Nodes;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// A child that STOPS READING its stdin (review 2026-11-14, blocker 1). The dispatcher blocked in a
/// write to it while holding the routing lock; a registration then switched to the new build and
/// its flush waited on that lock forever: the state file named the new build, new calls got
/// neither an answer nor an error, no list_changed, the watcher froze, the old child lived on.
/// A blocked synchronous pipe write ignores its cancellation token, so the in-process child
/// (whose stall IS cancellable) cannot stand in for it alone: the real-process tests are the proof.
/// </summary>
public class HangTests
{
    private static JsonObject Pad(int bytes) => new() { ["pad"] = new string('x', bytes) };

    private static bool IsAnswer(JsonObject m, int id) => Harness.IsResponse(m, id) && (m["result"] is not null || m["error"] is not null);

    [Fact]
    public async Task A_hung_REAL_old_child_does_not_wedge_the_swap_its_call_gets_an_error_and_it_is_killed()
    {
        await using var h = new Harness(Harness.Fast(o => o with { ChildWriteTimeout = TimeSpan.FromSeconds(1) }));
        await h.InitializeAsync();
        var oldPid = h.Relay.ActivePid!.Value;
        Assert.Equal("stopped-reading:build1", await h.CallAsync("stop-reading"));
        var big = Harness.NewId();
        await h.SendAsync(Harness.Call(big, "echo", Pad(4 << 20)));   // fills the pipe; the write blocks
        var queued = Harness.NewId();
        await h.SendAsync(Harness.Call(queued, "echo"));              // routed behind it
        await Task.Delay(300, TestContext.Current.CancellationToken);
        h.Register("build2");

        var lost = await h.ResponseAsync(big, TimeSpan.FromSeconds(30));
        Assert.Contains("stopped reading its input", (string?)lost["error"]?["message"]);
        // The call behind it is ANSWERED -- by the new build, or with an error if it reached the
        // dying one first. Never silence.
        await h.WaitForAsync(m => IsAnswer(m, queued), TimeSpan.FromSeconds(30), "an answer to the queued call");
        await h.WaitServingAsync("build2", TimeSpan.FromSeconds(60));
        Assert.Equal("echo:build2", await h.CallAsync("echo", timeout: TimeSpan.FromSeconds(30)));
        await h.WaitUntilAsync(() => h.ListChangedCount() >= 1, "tools/list_changed announced");
        await h.WaitUntilAsync(() => !ProcessTests.Alive(oldPid), "the hung child killed", TimeSpan.FromSeconds(30));
        var tick = h.Sink.Last!.WatcherTick;
        await h.WaitUntilAsync(() => h.Sink.Last!.WatcherTick > tick, "the watcher still ticking");
        Assert.Single(h.All(), m => Harness.IsResponse(m, big));
    }

    [Fact]
    public async Task A_hung_in_process_old_child_does_not_wedge_the_swap()
    {
        // Same shape, deterministic: build1 takes two writes (initialize, initialized), then its
        // stdin stops taking anything.
        var l = new InProcLauncher { Behavior = (_, build) => build == "build1" ? new FakeBehavior { StallWritesAfter = 2 } : new FakeBehavior() };
        await using var h = new Harness(Harness.Fast(o => o with { ChildWriteTimeout = TimeSpan.FromMilliseconds(500) }), l);
        await h.InitializeAsync();
        var old = l.Launched.First();
        var stuck = Harness.NewId();
        await h.SendAsync(Harness.Call(stuck, "echo"));
        await Task.Delay(100, TestContext.Current.CancellationToken);
        h.Register("build2");
        var resp = await h.ResponseAsync(stuck, TimeSpan.FromSeconds(10));
        Assert.Contains("stopped reading its input", (string?)resp["error"]?["message"]);
        await h.WaitServingAsync("build2");
        Assert.Equal("echo:build2", await h.CallAsync("echo", timeout: TimeSpan.FromSeconds(10)));
        await h.WaitUntilAsync(() => h.ListChangedCount() >= 1, "tools/list_changed announced");
        await old.Exited.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        Assert.Equal("build2", h.Sink.Last!.ChildBuild);
    }

    [Fact]
    public async Task Session_close_with_a_hung_REAL_child_kills_it_and_exits_promptly_not_after_the_exit_grace()
    {
        // The write timeout is far away here (60s): what must end the session at once is the EOF
        // path itself. Closing a child's stdin with a write blocked in it does not close the pipe,
        // and a child that stopped reading never sees an EOF anyway: it was waited on for the
        // whole ExitGrace (10s in production) on every session close.
        await using var h = new Harness(Harness.Fast(o => o with { ExitGrace = TimeSpan.FromSeconds(30), ChildWriteTimeout = TimeSpan.FromSeconds(60) }));
        await h.InitializeAsync();
        var pid = h.Relay.ActivePid!.Value;
        Assert.Equal("stopped-reading:build1", await h.CallAsync("stop-reading"));
        await h.SendAsync(Harness.Call(Harness.NewId(), "echo", Pad(4 << 20)));
        await Task.Delay(500, TestContext.Current.CancellationToken);
        var sw = Stopwatch.StartNew();
        Assert.Equal(0, await h.CloseClientAsync(TimeSpan.FromSeconds(90)));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(5), "session close took " + sw.Elapsed + " (grace is 30s)" + h.Diagnose());
        await h.WaitUntilAsync(() => !ProcessTests.Alive(pid), "the hung child killed", TimeSpan.FromSeconds(10));
    }
}
