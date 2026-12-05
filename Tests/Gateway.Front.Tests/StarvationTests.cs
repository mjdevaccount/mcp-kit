using System.Diagnostics;

namespace Mcp.Gateway.Front.Tests;

/// <summary>Tests that load the whole process (the thread pool) run alone, never beside the rest.</summary>
[CollectionDefinition(nameof(Alone), DisableParallelization = true)]
public sealed class Alone;

/// <summary>
/// THREAD-POOL STARVATION (review 2026-11-14, third: finding 4). Every child pipe used to park a
/// pool thread (a synchronous pipe behind ReadLineAsync / WriteAsync), and each write to a child
/// was a Task.Run whose timeout clock started when it was QUEUED. On a busy or small (&lt;= 4 core)
/// host the queued write started late, its timeout fired first, and the front KILLED A HEALTHY
/// CHILD. The fix is at the cause: pipes are served by dedicated threads, and the write timeout
/// counts only while a write is really executing in the pipe.
/// </summary>
[Collection(nameof(Alone))]
public class StarvationTests
{
    /// <summary>
    /// Keeps the thread pool's queue <paramref name="latency"/> deep: every queued work item waits
    /// about that long for a thread, however many threads the pool adds meanwhile. Its own loop is a
    /// dedicated thread, so it is not starved by what it does.
    /// </summary>
    internal sealed class PoolHog : IDisposable
    {
        private const int ItemMs = 100;
        private volatile bool _stop;
        private readonly Thread _thread;

        public PoolHog(TimeSpan latency)
        {
            _thread = new Thread(() =>
            {
                while (!_stop)
                {
                    var target = Math.Max(1, ThreadPool.ThreadCount) * (latency.TotalMilliseconds / ItemMs);
                    while (!_stop && ThreadPool.PendingWorkItemCount < target)
                        ThreadPool.UnsafeQueueUserWorkItem(_ => { if (!_stop) Thread.Sleep(ItemMs); }, null);
                    Thread.Sleep(10);
                }
            }) { IsBackground = true, Name = "pool-hog" };
            _thread.Start();
        }

        public void Dispose()
        {
            _stop = true;
            _thread.Join();
        }
    }

    /// <summary>
    /// How many pool threads are PARKED (in a blocking call): more work items than the pool has
    /// threads are queued at once; the pool's threads minus the items that started are busy. The
    /// FEWEST over the reads: a thread parked on a pipe is parked on EVERY read, for the child's
    /// whole life, while the test host's own bursts (measured: 16-18 threads busy for 1.5-3s as
    /// the parallel phase ends, 2026-11-14 run plain-10) and a thread busy for a moment come and
    /// go. So a burst can only RAISE a read, never hide a permanent park: reading on (up to
    /// <paramref name="maxReads"/>, ~0.55s each) until one read is at or under
    /// <paramref name="stopAt"/> is sound. Measured on a dedicated thread (a pool thread measuring
    /// would park itself).
    /// </summary>
    private static Task<(int Parked, string Detail)> ParkedPoolThreadsAsync(int maxReads, int stopAt = -1)
    {
        var tcs = new TaskCompletionSource<(int, string)>(TaskCreationOptions.RunContinuationsAsynchronously);
        new Thread(() =>
        {
            var reads = new List<int>();
            var detail = "";
            for (var attempt = 0; attempt < maxReads && (reads.Count == 0 || reads.Min() > stopAt); attempt++)
            {
                // More items than threads, each holding its thread until the gate opens: every FREE
                // thread takes exactly one. Parked = threads the pool has NOW minus items started, so
                // a thread the pool injects during the window counts on both sides and cancels out
                // (counting only items that did not start read a burst of injection as "no park":
                // the pipes-on-pool mutant survived that way, 2026-11-14).
                var n = ThreadPool.ThreadCount + 8;
                var started = 0;
                // Never disposed: an item that runs late must not touch a disposed event (that would
                // be an unhandled exception on a pool thread, which ends the test host).
                var gate = new ManualResetEventSlim(false);
                for (var i = 0; i < n; i++)
                    ThreadPool.UnsafeQueueUserWorkItem(_ => { Interlocked.Increment(ref started); try { gate.Wait(5000); } catch (Exception) { } }, null);
                Thread.Sleep(250);
                var threads = ThreadPool.ThreadCount;
                var parked = Math.Max(0, threads - Volatile.Read(ref started));
                reads.Add(parked);
                detail += " [threads " + threads + ", parked " + parked + "]";
                gate.Set();
                Thread.Sleep(300);
            }
            tcs.TrySetResult((reads.Min(), detail));
        }) { IsBackground = true, Name = "parked-meter" }.Start();
        return tcs.Task;
    }

    [Fact]
    public async Task No_pool_thread_is_parked_on_a_pipe_while_children_sit_idle()
    {
        // What the test host parks by itself, before any front exists.
        Assert.Equal(0, Harness.Open);   // the premise: nothing else of this suite is running
        var (baseline, baseDetail) = await ParkedPoolThreadsAsync(6);
        // Three real children (two swaps, the old ones held by a long probation): the old code
        // parked two pool threads per child (stdout, stderr) plus one for the client's stdin, for
        // their whole life -- 7 here (measured 2026-11-14), against 0 for dedicated threads.
        await using var h = new Harness(Harness.Fast(o => o with { ProbationWindow = TimeSpan.FromMinutes(5) }));
        await h.InitializeAsync();
        foreach (var b in new[] { "build2", "build3" })
        {
            h.Register(b);
            await h.WaitServingAsync(b, TimeSpan.FromSeconds(60));
        }
        Assert.Equal("echo:build3", await h.CallAsync("echo"));
        Assert.True(h.Relay.LiveChildren == 3, "expected 3 live children, saw " + h.Relay.LiveChildren + h.Diagnose());
        await Task.Delay(300, TestContext.Current.CancellationToken);
        var (parked, detail) = await ParkedPoolThreadsAsync(30, stopAt: baseline + 2);
        detail += " (harnesses open: " + Harness.Open + ")";
        Assert.True(parked - baseline <= 2,
            "a front with three idle children parks " + (parked - baseline) + " more pool thread(s) than none. Baseline:" + baseDetail + " With the front:" + detail);
    }

    [Fact]
    public async Task A_starved_thread_pool_never_gets_a_healthy_child_killed_and_every_call_is_answered()
    {
        await using var h = new Harness(Harness.Fast(o => o with { ChildWriteTimeout = TimeSpan.FromSeconds(1) }));
        await h.InitializeAsync();
        var pid = h.Relay.ActivePid!.Value;
        Assert.Equal("echo:build1", await h.CallAsync("echo"));

        var ids = new List<int>();
        var sw = Stopwatch.StartNew();
        // Sent from a DEDICATED thread: the test's own continuations wait in the same starved queue.
        var sender = new Thread(() =>
        {
            using var hog = new PoolHog(TimeSpan.FromSeconds(3));
            Thread.Sleep(1000);   // let the queue reach its depth before the first call
            for (var i = 0; i < 4; i++)
            {
                var id = Harness.NewId();
                lock (ids) ids.Add(id);
                h.Send(Harness.Call(id, "echo"));
                Thread.Sleep(1000);
            }
            Thread.Sleep(2000);
        }) { IsBackground = true };
        sender.Start();
        await Task.Run(sender.Join, TestContext.Current.CancellationToken);
        Assert.True(sw.Elapsed > TimeSpan.FromSeconds(6), "the hog ran its course");

        foreach (var id in ids)
        {
            var resp = await h.ResponseAsync(id, TimeSpan.FromSeconds(60));
            Assert.Equal("echo:build1", Harness.TextOf(resp));
        }
        Assert.Equal(pid, h.Relay.ActivePid);
        Assert.DoesNotContain(h.Log, x => x.Contains("stopped reading its input"));
        Assert.True(ProcessTests.Alive(pid), "the healthy child is alive" + h.Diagnose());
    }
}
