using System.Diagnostics;
using System.Text.Json.Nodes;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// The client side: stdin is always read (parking, pings, close), cancels, and what the relay
/// refuses to pass through (review 2026-11-14, findings 3, 4, 9).
/// </summary>
public class ClientTests
{
    private static Harness NoChild(out InProcLauncher l, TimeSpan? noChildWait = null)
    {
        l = new InProcLauncher { FailLaunch = _ => true };
        return new Harness(Harness.Fast(o => o with
        {
            PollInterval = o.PollInterval, InitTimeout = o.InitTimeout, NoChildWait = noChildWait ?? TimeSpan.FromSeconds(60),
            RetryBackoff = [TimeSpan.FromMilliseconds(100)],
        }), l);
    }

    [Fact]
    public async Task Session_close_with_no_child_and_a_parked_request_exits_within_a_second()
    {
        await using var h = NoChild(out _);
        await h.SendAsync(Harness.Call(Harness.NewId(), "echo"));   // parked: no child will ever come
        await Task.Delay(200, TestContext.Current.CancellationToken);
        var sw = Stopwatch.StartNew();
        Assert.Equal(0, await h.CloseClientAsync(TimeSpan.FromSeconds(5)));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(1), "exit took " + sw.Elapsed);
    }

    [Fact]
    public async Task Session_close_while_a_new_child_hangs_in_its_handshake_exits_within_a_second()
    {
        var l = new InProcLauncher { Behavior = (n, _) => new FakeBehavior { HangInit = n > 1 } };
        await using var h = new Harness(Harness.Fast(o => o with { PollInterval = o.PollInterval, InitTimeout = TimeSpan.FromMinutes(5), ExitGrace = TimeSpan.FromMilliseconds(200) }), l);
        await h.InitializeAsync();
        h.Register("build2");
        await h.WaitUntilAsync(() => l.Launched.Count == 2, "swap in progress");
        var sw = Stopwatch.StartNew();
        Assert.Equal(0, await h.CloseClientAsync(TimeSpan.FromSeconds(5)));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(1), "exit took " + sw.Elapsed);
        Assert.All(l.Launched, c => Assert.True(c.Exited.IsCompleted));
    }

    [Fact]
    public async Task Session_close_while_routing_is_stuck_on_a_child_that_stopped_reading_exits_within_a_second()
    {
        // The dispatcher is blocked writing to a child whose stdin is full. EOF must not wait for
        // routing to finish: it waits ShutdownFlush, then cancels the write.
        var l = new InProcLauncher { Behavior = (_, _) => new FakeBehavior { StallWritesAfter = 2 } };
        await using var h = new Harness(Harness.Fast(o => o with { PollInterval = o.PollInterval, ExitGrace = TimeSpan.FromMilliseconds(200) }), l);
        await h.InitializeAsync();
        await h.SendAsync(Harness.Call(Harness.NewId(), "echo"));   // the write that never completes
        await h.SendAsync(Harness.Call(Harness.NewId(), "echo"));   // queued behind it
        await Task.Delay(200, TestContext.Current.CancellationToken);
        var sw = Stopwatch.StartNew();
        Assert.Equal(0, await h.CloseClientAsync(TimeSpan.FromSeconds(10)));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(2), "exit took " + sw.Elapsed);
    }

    [Fact]
    public async Task With_no_child_a_ping_is_answered_by_the_front_at_once()
    {
        await using var h = NoChild(out _);
        await h.SendAsync(Harness.Call(Harness.NewId(), "echo"));   // parked ahead of it
        var ping = Harness.NewId();
        var sw = Stopwatch.StartNew();
        await h.SendAsync(Harness.Request(ping, "ping"));
        var resp = await h.ResponseAsync(ping, TimeSpan.FromSeconds(2));
        Assert.NotNull(resp["result"]);
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(1));
    }

    [Fact]
    public async Task Parked_messages_reach_the_first_child_in_order_with_one_initialize()
    {
        var l = new InProcLauncher { FailLaunch = n => n == 1 };
        await using var h = new Harness(Harness.Fast(), l);
        await h.InitializeAsync();   // parked until the respawn after the failed start
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        var seen = l.Launched.Single().Seen.Select(s => (string?)JsonNode.Parse(s)!["method"]).ToList();
        Assert.Equal(["initialize", "notifications/initialized", "tools/call"], seen);
    }

    [Fact]
    public async Task A_parked_request_past_its_deadline_gets_an_error_never_silence()
    {
        await using var h = NoChild(out _, TimeSpan.FromMilliseconds(400));
        var id = Harness.NewId();
        await h.SendAsync(Harness.Call(id, "echo"));
        var resp = await h.ResponseAsync(id, TimeSpan.FromSeconds(5));
        Assert.Contains("no MCP gateway child came up", (string?)resp["error"]?["message"]);
    }

    [Fact]
    public async Task A_cancelled_parked_request_never_reaches_a_child_and_gets_no_response()
    {
        var l = new InProcLauncher { FailLaunch = n => n <= 3 };
        await using var h = new Harness(Harness.Fast(o => o with { PollInterval = o.PollInterval, InitTimeout = o.InitTimeout, RetryBackoff = [TimeSpan.FromMilliseconds(300)] }), l);
        var id = Harness.NewId();
        await h.SendAsync(Harness.Call(id, "echo"));
        await h.SendAsync(Harness.Cancel(id));
        await h.WaitUntilAsync(() => !l.Launched.IsEmpty, "a child comes up");
        Assert.True(await h.NoMessageAsync(m => Harness.IsResponse(m, id), TimeSpan.FromMilliseconds(500)));
        Assert.DoesNotContain(l.Launched.Single().Seen, s => s.Contains("\"id\":" + id));
    }

    [Fact]
    public async Task A_cancelled_call_is_released_from_its_child_after_the_grace_and_a_late_answer_is_dropped()
    {
        var l = new InProcLauncher { Behavior = (_, _) => new FakeBehavior { IgnoreCancel = true } };
        await using var h = new Harness(Harness.Fast(o => o with
        {
            PollInterval = o.PollInterval, InitTimeout = o.InitTimeout, CancelGrace = TimeSpan.FromMilliseconds(200),
            ExitGrace = TimeSpan.FromSeconds(10), DrainTimeout = TimeSpan.FromMinutes(30),
        }), l);
        await h.InitializeAsync();
        var old = l.Launched.First();
        var id = Harness.NewId();
        await h.SendAsync(Harness.Call(id, "slow", new JsonObject { ["ms"] = 1500 }));
        await Task.Delay(100, TestContext.Current.CancellationToken);
        await h.SendAsync(Harness.Cancel(id));
        await Task.Delay(400, TestContext.Current.CancellationToken);   // past the grace: the id no longer pins the old child
        h.Register("build2");
        await h.WaitServingAsync("build2");
        // The drain does not wait 30 minutes for a call the client gave up on: the old child gets
        // EOF at once, finishes in hand, exits -- and its late answer is dropped, not forwarded.
        await old.Exited.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        await h.WaitUntilAsync(() => h.Log.Any(x => x.Contains("dropped a response for id " + id)), "late answer dropped");
        Assert.DoesNotContain(h.All(), m => Harness.IsResponse(m, id));
    }

    [Fact]
    public async Task An_answer_inside_the_cancel_grace_is_forwarded_once()
    {
        var l = new InProcLauncher { Behavior = (_, _) => new FakeBehavior { AnswerCancelled = true } };
        await using var h = new Harness(Harness.Fast(o => o with { PollInterval = o.PollInterval, InitTimeout = o.InitTimeout, CancelGrace = TimeSpan.FromSeconds(5) }), l);
        await h.InitializeAsync();
        var id = Harness.NewId();
        await h.SendAsync(Harness.Call(id, "slow", new JsonObject { ["ms"] = 5000 }));
        await Task.Delay(100, TestContext.Current.CancellationToken);
        await h.SendAsync(Harness.Cancel(id));
        await h.ResponseAsync(id, TimeSpan.FromSeconds(3));
        await Task.Delay(200, TestContext.Current.CancellationToken);
        Assert.Single(h.All(), m => Harness.IsResponse(m, id));
    }

    [Fact]
    public async Task Non_JSON_child_stdout_is_dropped_and_logged_never_forwarded()
    {
        var l = new InProcLauncher { Behavior = (_, _) => new FakeBehavior { Garbage = "Unhandled exception. secret-ish text" } };
        await using var h = new Harness(Harness.Fast(), l);
        await h.InitializeAsync();
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        Assert.DoesNotContain(h.Received, r => r.Contains("Unhandled"));
        Assert.Contains(h.Log, x => x.Contains("non-JSON line"));
        Assert.DoesNotContain(h.Log, x => x.Contains("secret-ish"));
    }

    [Fact]
    public async Task A_request_nested_deeper_than_64_levels_is_still_routed_and_answered()
    {
        await using var h = new Harness(Harness.Fast(), new InProcLauncher());
        await h.InitializeAsync();
        JsonNode nest = new JsonArray();
        for (var i = 0; i < 99; i++) nest = new JsonArray(nest);
        Assert.Equal("depth:99", await h.CallAsync("depth", new JsonObject { ["nest"] = nest }));
    }
}
