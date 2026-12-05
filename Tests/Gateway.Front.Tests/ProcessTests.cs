using System.Diagnostics;
using System.Text.Json.Nodes;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// The swap through REAL child processes (dotnet + the fake server in per-build dirs): the promises
/// that depend on process behaviour -- pipes, exit, env blocks. Kept few and with generous bounds;
/// the relay's timing logic is pinned deterministically in process (RelayTests, ProbationTests,
/// ClientTests).
/// </summary>
public class ProcessTests
{
    [Fact]
    public async Task Relays_initialize_and_calls_to_the_registered_build()
    {
        await using var h = new Harness();
        await h.InitializeAsync();
        Assert.Equal("echo:build1", await h.CallAsync("echo"));
        Assert.Equal("build1", h.Sink.Last!.ChildBuild);
    }

    [Fact]
    public async Task A_tool_call_in_flight_at_swap_time_completes_on_the_old_build_and_the_old_process_exits()
    {
        await using var h = new Harness();
        await h.InitializeAsync();
        var oldPid = h.Relay.ActivePid!.Value;
        var slowId = Harness.NewId();
        // 10s, not 2.5s: the swap + echo below take ~1.7s alone and more under a loaded full-suite
        // run, and an old child that already answered and exited is correct, not a failure
        // (repeat-run 2026-11-14: 4 of 20 full runs lost that race at 2.5s).
        await h.SendAsync(Harness.Call(slowId, "slow", new JsonObject { ["ms"] = 10000 }));
        await Task.Delay(300, TestContext.Current.CancellationToken);

        h.Register("build2");
        await h.WaitServingAsync("build2", TimeSpan.FromSeconds(60));
        Assert.Equal("echo:build2", await h.CallAsync("echo"));
        Assert.True(Alive(oldPid), "the old child must stay up while it owes an answer" + h.Diagnose());

        var slow = await h.ResponseAsync(slowId, TimeSpan.FromSeconds(60));
        Assert.Equal("slow-done:build1", Harness.TextOf(slow));
        await h.WaitUntilAsync(() => !Alive(oldPid), "old child exits after draining", TimeSpan.FromSeconds(60));
        Assert.Single(h.All(), m => Harness.IsResponse(m, slowId));
    }

    [Fact]
    public async Task The_new_child_process_gets_the_env_read_at_swap_time()
    {
        await using var h = new Harness(envForSpawn: n => new() { ["FAKE_SECRET"] = n == 1 ? "rotated-out" : "rotated-in" });
        await h.InitializeAsync();
        Assert.Equal("value:rotated-out", await h.CallAsync("env", new JsonObject { ["name"] = "FAKE_SECRET" }));

        h.Register("build1");   // same build re-registered: a credential rotation with no code change
        await h.WaitUntilAsync(() => h.Sink.Last?.SwapsOk == 1, "re-registration swap", TimeSpan.FromSeconds(60));
        Assert.Equal("value:rotated-in", await h.CallAsync("env", new JsonObject { ["name"] = "FAKE_SECRET" }));
        Assert.Contains("FAKE_SECRET", h.Sink.Last!.EnvReloaded);
    }

    [Fact]
    public async Task A_crashed_child_process_answers_its_open_calls_with_an_error_and_is_respawned()
    {
        await using var h = new Harness();
        await h.InitializeAsync();
        var slowId = Harness.NewId();
        await h.SendAsync(Harness.Call(slowId, "slow", new JsonObject { ["ms"] = 20000 }));
        await Task.Delay(300, TestContext.Current.CancellationToken);
        await h.SendAsync(Harness.Call(Harness.NewId(), "crash"));

        var lost = await h.ResponseAsync(slowId, TimeSpan.FromSeconds(60));
        Assert.Contains("exited before answering", (string?)lost["error"]?["message"]);
        // Respawned (after the 200ms test backoff) with the initialize replayed. Generous bound: a
        // real dotnet start on a loaded machine; the backoff ARITHMETIC is pinned in RelayTests.
        Assert.Equal("echo:build1", await h.CallAsync("echo", timeout: TimeSpan.FromSeconds(60)));
    }

    [Fact]
    public async Task Session_end_stops_every_child_process_and_removes_the_state_file()
    {
        await using var h = new Harness();
        await h.InitializeAsync();
        var pid = h.Relay.ActivePid!.Value;
        Assert.Equal(0, await h.CloseClientAsync());
        Assert.True(h.Sink.Removed);
        await h.WaitUntilAsync(() => !Alive(pid), "child exits on session end");
    }

    [Fact]
    public async Task Session_end_with_a_real_child_exits_promptly_not_after_the_exit_grace()
    {
        // The child's read loop sees EOF and disposes its Process; a Process disposed before it
        // raised Exited never raises it, and the shutdown sat out the whole grace (10s in prod).
        await using var h = new Harness(Harness.Fast(o => o with { ExitGrace = TimeSpan.FromSeconds(30) }));
        await h.InitializeAsync();
        for (var i = 0; i < 3; i++) Assert.Equal("echo:build1", await h.CallAsync("echo"));
        var sw = Stopwatch.StartNew();
        Assert.Equal(0, await h.CloseClientAsync(TimeSpan.FromSeconds(60)));
        Assert.True(sw.Elapsed < TimeSpan.FromSeconds(10), "session close took " + sw.Elapsed + " (grace is 30s)");
    }

    /// <summary>
    /// Is the process still RUNNING? A Linux ZOMBIE is not: it is dead (state Z, its memory and
    /// pipes released) and only waits for its parent -- this test host's runtime -- to reap it.
    /// Process.HasExited says false until that reap, and on a loaded runner the reap of a
    /// SIGKILLed child was measured not happening for 10s+ (CI run 43757682296 attempt 2; locally
    /// 2 of 30 runs under 48 busy loops: state Z, parent = the test host, HasExited=False). So
    /// "killed" read as "alive" and the outcome asserted was the runtime's bookkeeping, not
    /// whether the front killed its child.
    /// </summary>
    internal static bool Alive(int pid)
    {
        if (IsZombie(pid)) return false;
        try
        {
            using var p = Process.GetProcessById(pid);
            return !p.HasExited;
        }
        catch (ArgumentException) { return false; }
        catch (InvalidOperationException) { return false; }
    }

    /// <summary>/proc/&lt;pid&gt;/stat: "pid (comm) S ...", state after the LAST ')' (comm may hold one). False off Linux.</summary>
    private static bool IsZombie(int pid)
    {
        if (!OperatingSystem.IsLinux()) return false;
        try
        {
            var stat = File.ReadAllText("/proc/" + pid + "/stat");
            var close = stat.LastIndexOf(')');
            return close >= 0 && close + 2 < stat.Length && stat[close + 2] is 'Z' or 'X';
        }
        catch (IOException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }
}
