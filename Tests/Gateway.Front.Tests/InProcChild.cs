using System.Collections.Concurrent;
using System.Text.Json.Nodes;
using System.Threading.Channels;

namespace Mcp.Gateway.Front.Tests;

/// <summary>How one in-process child behaves. Every switch is a way a real new build can be bad.</summary>
internal sealed record FakeBehavior
{
    public bool FailInit { get; init; }
    public bool HangInit { get; init; }

    /// <summary>Answer initialize only after this long (a slow start: the swap's handshake is in flight).</summary>
    public TimeSpan? InitDelay { get; init; }
    public string? Proto { get; init; }
    public bool NoTools { get; init; }

    /// <summary>Exit right after answering initialize (the build that handshakes, then dies).</summary>
    public bool DieAfterInit { get; init; }

    /// <summary>Exit this long after answering tools/list (dies on probation).</summary>
    public TimeSpan? DieAfterList { get; init; }

    public string? Instructions { get; init; }

    /// <summary>Respond to a cancelled call anyway (SDK: a handler that ignores its token).</summary>
    public bool AnswerCancelled { get; init; }

    /// <summary>`slow` ignores a cancel and answers when done (a handler that never reads its token).</summary>
    public bool IgnoreCancel { get; init; }

    /// <summary>Write this non-JSON line to stdout right after initialize.</summary>
    public string? Garbage { get; init; }

    /// <summary>
    /// System.Diagnostics.Process semantics: the Exited event comes AFTER stdout EOF, and never at
    /// all once the Process is disposed. The relay disposes on EOF, so a waiter on Exited alone
    /// stalls for the whole exit grace (the 10s session close, 2026-11-14).
    /// </summary>
    public bool ExitedLostOnDispose { get; init; }

    /// <summary>After this many lines, stdin stops accepting (a full pipe the child never reads).</summary>
    public int? StallWritesAfter { get; init; }

    /// <summary>Every write after the first <c>WriteDelayAfter</c> takes this long in the pipe (a slow but MOVING reader).</summary>
    public TimeSpan? WriteDelay { get; init; }

    public int WriteDelayAfter { get; init; }

    /// <summary>The `held` tool answers only once this completes (a call whose end the TEST decides).</summary>
    public Task? Hold { get; init; }
}

/// <summary>
/// The fake server's protocol, in process: deterministic timing (no dotnet host start, no AV scan
/// of a fresh DLL), so the relay's LOGIC -- backoff, probation, parking, cancel -- is tested by
/// its own clock and not by how loaded the machine is. Every delay of a behaviour runs on the
/// launcher's TimeProvider: the relay's own, so a FakeTimeProvider test moves both at once. Real-process behaviour has its own tests
/// (ProcessTests, UnitTests job object).
/// </summary>
internal sealed class InProcChild : IChildConnection
{
    private static int s_pid = 50_000;
    private readonly Channel<string> _in = Channel.CreateUnbounded<string>();
    private readonly Channel<string> _out = Channel.CreateUnbounded<string>();
    private readonly TaskCompletionSource _exited = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly ConcurrentDictionary<string, CancellationTokenSource> _calls = new();
    private readonly ConcurrentDictionary<string, TaskCompletionSource<JsonNode?>> _asks = new();
    private readonly FakeBehavior _b;
    private readonly TimeProvider _time;
    private int _askSeq;

    public InProcChild(string dll, IReadOnlyDictionary<string, string> env, FakeBehavior behavior, TimeProvider time)
    {
        Dll = dll;
        Env = env;
        _b = behavior;
        _time = time;
        Pid = Interlocked.Increment(ref s_pid);
        _ = Task.Run(RunAsync);
    }

    public int Pid { get; }
    public string Dll { get; }
    public IReadOnlyDictionary<string, string> Env { get; }
    public string Build => new DirectoryInfo(Path.GetDirectoryName(Dll)!).Name;
    public Task Exited => _exited.Task;
    public ConcurrentQueue<string> Seen { get; } = new();
    public bool Disposed { get; private set; }

    public async Task<string?> ReadLineAsync(CancellationToken ct)
    {
        try { return await _out.Reader.ReadAsync(ct); }
        catch (ChannelClosedException) { return null; }
    }

    private int _writes;
    private long _writeStarted;
    private long _writeTakes;   // ticks a WriteDelay write takes IN THE PIPE; 0 = unbounded (a normal or stalled write)
    private readonly SemaphoreSlim _pipe = new(1, 1);   // async waiters are FIFO: lines go in call order
    private readonly CancellationTokenSource _dead = new();

    /// <summary>
    /// A WriteDelay write is in the pipe for EXACTLY its delay, never longer: the child "reads" it
    /// in that time. What follows -- the timer firing late, the continuation that clears the stamp
    /// waiting for a pool thread -- is this fake's own scheduling, which ProcessChild does not have
    /// (its dedicated thread clears the stamp the moment WriteFile returns). Reported raw, that
    /// latency was charged to the CHILD: on a loaded CI runner a 0.7s write read as 1s+ and the
    /// relay killed a healthy child (run 43757682296), so the test measured the runner, not the
    /// relay's rule. Capped, the slow-but-moving child is slow by construction, whatever the load.
    /// </summary>
    public TimeSpan? WriteRunningFor
    {
        get
        {
            var t = Volatile.Read(ref _writeStarted);
            if (t == 0) return null;
            var running = _time.GetElapsedTime(t);
            var takes = Volatile.Read(ref _writeTakes);
            return takes > 0 && running.Ticks > takes ? TimeSpan.FromTicks(takes) : running;
        }
    }

    /// <summary>Like ProcessChild: queued in call order (the semaphore wait starts synchronously), never blocking the caller.</summary>
    public async Task WriteLineAsync(string line, CancellationToken ct)
    {
        await _pipe.WaitAsync(ct);
        try
        {
            if (_exited.Task.IsCompleted) throw new IOException("child stdin is closed");
            var n = Interlocked.Increment(ref _writes);
            var stalls = _b.StallWritesAfter is int s && n > s;   // a stalled write is unbounded: never capped
            var takes = !stalls && _b.WriteDelay is { } wd && n > _b.WriteDelayAfter ? wd.Ticks : 0;
            Volatile.Write(ref _writeTakes, takes);
            Volatile.Write(ref _writeStarted, _time.GetTimestamp());
            using var either = CancellationTokenSource.CreateLinkedTokenSource(ct, _dead.Token);
            try
            {
                // A full pipe: it ends only when the child dies (the pipe breaks) or the write is cancelled.
                if (_b.StallWritesAfter is int stall && n > stall) await Task.Delay(Timeout.Infinite, either.Token);
                if (_b.WriteDelay is { } d && n > _b.WriteDelayAfter) await Task.Delay(d, _time, either.Token);
            }
            catch (OperationCanceledException) when (_dead.IsCancellationRequested) { throw new IOException("child stdin is broken (the child died)"); }
            if (!_in.Writer.TryWrite(line)) throw new IOException("child stdin is closed");
        }
        finally
        {
            Volatile.Write(ref _writeStarted, 0);
            _pipe.Release();
        }
    }

    public void CloseInput() => _in.Writer.TryComplete();

    public void Kill() => Die();

    public ValueTask DisposeAsync()
    {
        Disposed = true;
        return ValueTask.CompletedTask;
    }

    /// <summary>Process exit: stdin and stdout close, Exited completes.</summary>
    public void Die()
    {
        try { _dead.Cancel(); } catch (ObjectDisposedException) { }
        _in.Writer.TryComplete();
        _out.Writer.TryComplete();
        if (!_b.ExitedLostOnDispose) { _exited.TrySetResult(); return; }
        _ = Task.Run(async () =>
        {
            await Task.Delay(TimeSpan.FromMilliseconds(200), _time);
            if (!Disposed) _exited.TrySetResult();
        });
    }

    private void Send(JsonObject o)
    {
        if (!_exited.Task.IsCompleted) _out.Writer.TryWrite(o.ToJsonString(Relay.WriteOptions));
    }

    private static JsonObject Result(JsonNode? id, JsonNode result) =>
        new() { ["jsonrpc"] = "2.0", ["id"] = id?.DeepClone(), ["result"] = result };

    private static JsonObject Text(string s) =>
        new() { ["content"] = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = s }) };

    private async Task RunAsync()
    {
        var running = new List<Task>();
        await foreach (var line in _in.Reader.ReadAllAsync())
        {
            Seen.Enqueue(line);
            if (JsonNode.Parse(line, null, Relay.ParseOptions) is JsonObject m) running.Add(Task.Run(() => HandleAsync(m)));
        }
        // stdin EOF: like the SDK host, finish what is in hand, then exit.
        await Task.WhenAll(running);
        Die();
    }

    private async Task HandleAsync(JsonObject msg)
    {
        var id = msg["id"];
        var method = (string?)msg["method"];
        switch (method)
        {
            case "initialize":
                if (_b.HangInit) return;
                if (_b.InitDelay is { } delay) await Task.Delay(delay, _time);
                if (_b.FailInit)
                {
                    Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id?.DeepClone(),
                        ["error"] = new JsonObject { ["code"] = -32603, ["message"] = "fake init failure" } });
                    return;
                }
                var result = new JsonObject
                {
                    ["protocolVersion"] = _b.Proto ?? (string?)msg["params"]?["protocolVersion"],
                    ["capabilities"] = new JsonObject { ["tools"] = new JsonObject { ["listChanged"] = false } },
                    ["serverInfo"] = new JsonObject { ["name"] = "fake", ["version"] = Build },
                };
                if (_b.Instructions is not null) result["instructions"] = _b.Instructions;
                Send(Result(id, result));
                if (_b.Garbage is not null) _out.Writer.TryWrite(_b.Garbage);
                if (_b.DieAfterInit) Die();
                return;
            case "tools/list":
                Send(Result(id, new JsonObject { ["tools"] = _b.NoTools ? new JsonArray() : new JsonArray(new JsonObject { ["name"] = "echo-" + Build }) }));
                if (_b.DieAfterList is { } after)
                {
                    await Task.Delay(after, _time);
                    Die();
                }
                return;
            case "notifications/cancelled":
                if (_calls.TryRemove(msg["params"]?["requestId"]?.ToJsonString() ?? "", out var cts)) cts.Cancel();
                return;
            case "tools/call":
                await CallAsync(msg, id);
                return;
            case null when id is not null:
                if (_asks.TryRemove(id.ToJsonString(), out var waiter)) waiter.TrySetResult(msg["result"]);
                return;
            default:
                if (id is not null) Send(Result(id, new JsonObject()));
                return;
        }
    }

    private async Task CallAsync(JsonObject msg, JsonNode? id)
    {
        var name = (string?)msg["params"]?["name"];
        var args = msg["params"]?["arguments"];
        var key = id?.ToJsonString() ?? "null";
        using var cts = new CancellationTokenSource();
        _calls[key] = cts;
        try
        {
            switch (name)
            {
                case "slow":
                    try { await Task.Delay(TimeSpan.FromMilliseconds((int?)args?["ms"] ?? 1000), _time, _b.IgnoreCancel ? CancellationToken.None : cts.Token); }
                    catch (OperationCanceledException) when (!_b.AnswerCancelled) { return; }   // SDK: no response
                    catch (OperationCanceledException) { }
                    Send(Result(id, Text("slow-done:" + Build)));
                    return;
                case "held":
                    await (_b.Hold ?? Task.CompletedTask);
                    Send(Result(id, Text("held-done:" + Build)));
                    return;
                case "env":
                    var v = Env.GetValueOrDefault((string?)args?["name"] ?? "");
                    Send(Result(id, Text(v is null ? "(unset)" : "value:" + v)));
                    return;
                case "crash":
                    Die();
                    return;
                case "ask":
                    var askId = _askSeq++;   // 0, 1, ... in EVERY child: ids collide across children
                    var tcs = new TaskCompletionSource<JsonNode?>(TaskCreationOptions.RunContinuationsAsynchronously);
                    _asks[askId.ToString()] = tcs;
                    Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = askId, ["method"] = "roots/list" });
                    var got = await tcs.Task;
                    Send(Result(id, Text("asked:" + Build + ":" + got?["roots"]?.ToJsonString())));
                    return;
                case "ask-then-cancel":
                    var cid = _askSeq++;
                    Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = cid, ["method"] = "roots/list" });
                    Send(new JsonObject { ["jsonrpc"] = "2.0", ["method"] = "notifications/cancelled",
                        ["params"] = new JsonObject { ["requestId"] = cid } });
                    Send(Result(id, Text("cancelled-ask:" + Build)));
                    return;
                case "depth":
                    var d = 0;
                    for (var n = args?["nest"]; n is JsonArray a && a.Count > 0; n = a[0]) d++;
                    Send(Result(id, Text("depth:" + d)));
                    return;
                default:
                    Send(Result(id, Text("echo:" + Build)));
                    return;
            }
        }
        finally { _calls.TryRemove(key, out _); }
    }
}

internal sealed class InProcLauncher : IChildLauncher
{
    private int _n;

    /// <summary>Behaviour of spawn number n (1-based) for a given build.</summary>
    public Func<int, string, FakeBehavior> Behavior { get; set; } = (_, _) => new FakeBehavior();

    public ConcurrentQueue<InProcChild> Launched { get; } = new();

    /// <summary>Spawn numbers whose START fails (the process never runs).</summary>
    public Func<int, bool> FailLaunch { get; set; } = _ => false;

    /// <summary>The clock every child's behaviour runs on (Harness sets the relay's fake clock here).</summary>
    public TimeProvider Time { get; set; } = TimeProvider.System;

    public IChildConnection Launch(string dll, IReadOnlyDictionary<string, string> env)
    {
        var n = Interlocked.Increment(ref _n);
        if (FailLaunch(n)) throw new IOException("fake launch failure " + n);
        var c = new InProcChild(dll, env, Behavior(n, new DirectoryInfo(Path.GetDirectoryName(dll)!).Name), Time);
        Launched.Enqueue(c);
        return c;
    }
}
