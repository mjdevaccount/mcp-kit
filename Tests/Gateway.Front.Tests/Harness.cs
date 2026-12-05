using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Time.Testing;

namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// A front under test with a scripted client on its stdio, a real current.txt, and an env factory
/// the test controls per spawn. Children are either IN-PROCESS (InProcLauncher: deterministic) or
/// real processes (the fake server copied into per-build directories, like Gateway/bin/live/&lt;build&gt;/).
///
/// Its files live under the TEST OUTPUT directory (TestRoot), never the shared %TEMP% top level:
/// gwfront-* directories there broke another repo's tests that enumerate %TEMP% (2026-11-14).
/// </summary>
internal sealed class Harness : IAsyncDisposable
{
    public string Root { get; }
    public string PointerPath { get; }
    public MemorySink Sink { get; } = new();
    public Relay Relay { get; }
    public ConcurrentQueue<string> Log { get; } = new();
    public ConcurrentQueue<string> Received { get; } = new();
    public Func<int, Dictionary<string, string>> EnvForSpawn { get; set; } = _ => [];
    public ConcurrentQueue<SpawnKind> Kinds { get; } = new();
    public InProcLauncher? InProc { get; }
    public Func<SpawnKind, (Dictionary<string, string>, EnvReport)>? EnvOverride { get; set; }
    public int Spawns => _spawns;

    /// <summary>The relay's clock when the test drives it (null = TimeProvider.System, real time).</summary>
    public FakeTimeProvider? Clock { get; }
    public RelayOptions Options { get; }
    public bool RealProcesses => InProc is null;

    private static int s_ids = 100;
    private static int s_open;

    /// <summary>Harnesses constructed and not yet disposed, in this test host.</summary>
    public static int Open => Volatile.Read(ref s_open);
    private int _spawns;
    private readonly AnonymousPipeServerStream _toFront = new(PipeDirection.Out);
    private readonly AnonymousPipeServerStream _fromFront = new(PipeDirection.In);
    private readonly StreamWriter _clientWriter;
    private readonly StreamReader _frontIn;
    private readonly StreamWriter _frontOut;
    private readonly Task<int> _run;
    private readonly Task _reader;
    private long _stampTick;
    private readonly object _sendLock = new();

    /// <summary>Per-run root inside the test output dir; stale runs (a crashed host) are swept here.</summary>
    public static string TestRoot { get; } = InitTestRoot();

    private static string InitTestRoot()
    {
        var root = Path.Combine(AppContext.BaseDirectory, "gwf-runs");
        Directory.CreateDirectory(root);
        foreach (var d in Directory.GetDirectories(root))
        {
            try { if (Directory.GetLastWriteTimeUtc(d) < DateTime.UtcNow.AddHours(-1)) Directory.Delete(d, true); }
            catch (Exception) { /* held by a live run */ }
        }
        return root;
    }

    /// <param name="envForSpawn">
    /// Set HERE, not after construction: the relay starts its first child inside this constructor,
    /// and an EnvForSpawn assigned afterwards raced that start (spawn 1 then got the default env --
    /// a loaded-runner failure of The_new_child_process_gets_the_env_read_at_swap_time, 2026-11-14).
    /// </param>
    public Harness(RelayOptions? options = null, InProcLauncher? inProc = null, IFrontStateSink? sink = null,
        Func<PointerReading>? pointerOverride = null, Func<int, Dictionary<string, string>>? envForSpawn = null,
        FakeTimeProvider? clock = null)
    {
        Interlocked.Increment(ref s_open);
        InProc = inProc;
        Clock = clock;
        Options = options ?? Fast();
        // One clock for the relay AND the in-process children it talks to: a child's InitDelay or
        // DieAfterList then elapses only when the test moves the clock, never because CI was slow.
        if (clock is not null && inProc is not null) inProc.Time = clock;
        if (envForSpawn is not null) EnvForSpawn = envForSpawn;
        Root = Path.Combine(TestRoot, Guid.NewGuid().ToString("N")[..10]);
        Directory.CreateDirectory(Root);
        PointerPath = Path.Combine(Root, "current.txt");
        Register("build1");

        _frontIn = new StreamReader(new AnonymousPipeClientStream(PipeDirection.In, _toFront.ClientSafePipeHandle), new UTF8Encoding(false));
        _frontOut = new StreamWriter(new AnonymousPipeClientStream(PipeDirection.Out, _fromFront.ClientSafePipeHandle), new UTF8Encoding(false));
        _clientWriter = new StreamWriter(_toFront, new UTF8Encoding(false)) { AutoFlush = true };

        var pointer = new GatewayPointer(PointerPath);
        var state = new FrontState { FrontPid = 4242, FrontStarted = DateTime.UtcNow };
        IChildLauncher launcher = inProc ?? (IChildLauncher)new ProcessChildLauncher(s => Log.Enqueue(Stamp() + s));
        Relay = new Relay(_frontIn, _frontOut, launcher, BuildEnv, pointerOverride ?? pointer.Read,
            Dll("build1"), sink ?? Sink, state, s => Log.Enqueue(Stamp() + s), Options, clock);
        _run = Task.Run(() => Relay.RunAsync());
        // A DEDICATED thread, never a pool thread parked on a pipe read: on a loaded runner the pool
        // is what starves, and a reader waiting in its queue made the FRONT look slow (finding 4).
        var done = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _reader = done.Task;
        new Thread(() =>
        {
            try
            {
                using var r = new StreamReader(_fromFront, new UTF8Encoding(false));
                string? line;
                while ((line = r.ReadLine()) is not null) Received.Enqueue(line);
            }
            catch (Exception) { /* the pipe closed under us at dispose */ }
            done.TrySetResult();
        }) { IsBackground = true, Name = "harness-client-reader" }.Start();
    }

    private static string Stamp() => DateTime.UtcNow.ToString("HH:mm:ss.fff ");

    public static RelayOptions Fast(Func<RelayOptions, RelayOptions>? tweak = null)
    {
        var o = new RelayOptions
        {
            PollInterval = TimeSpan.FromMilliseconds(50),
            InitTimeout = TimeSpan.FromSeconds(20),
            DrainTimeout = TimeSpan.FromSeconds(30),
            ExitGrace = TimeSpan.FromSeconds(5),
            NoChildWait = TimeSpan.FromSeconds(20),
            RetryBackoff = [TimeSpan.FromMilliseconds(200)],
            ProbationWindow = TimeSpan.Zero,
            CancelGrace = TimeSpan.FromMilliseconds(300),
            Heartbeat = TimeSpan.FromMilliseconds(100),
            ChildWriteTimeout = TimeSpan.FromSeconds(5),
        };
        return tweak is null ? o : tweak(o);
    }

    private (Dictionary<string, string>, EnvReport) BuildEnv(SpawnKind kind)
    {
        Kinds.Enqueue(kind);
        if (EnvOverride is not null) return EnvOverride(kind);
        var n = Interlocked.Increment(ref _spawns);
        var env = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        if (RealProcesses)
        {
            foreach (System.Collections.DictionaryEntry e in Environment.GetEnvironmentVariables())
                env[(string)e.Key] = (string)e.Value!;
        }
        foreach (var (k, v) in EnvForSpawn(n)) env[k] = v;
        return (env, new EnvReport([.. EnvForSpawn(n).Keys], [], [], []));
    }

    /// <summary>The build's DLL in Root/&lt;build&gt;/: the fake server for real processes, a placeholder in process.</summary>
    public string Dll(string build)
    {
        var dir = Path.Combine(Root, build);
        var dll = Path.Combine(dir, "Mcp.Gateway.Front.FakeServer.dll");
        if (File.Exists(dll)) return dll;
        Directory.CreateDirectory(dir);
        if (!RealProcesses)
        {
            File.WriteAllText(dll, "in-process build " + build);
            return dll;
        }
        var src = Path.Combine(AppContext.BaseDirectory, "fake-server");
        foreach (var f in Directory.GetFiles(src)) File.Copy(f, Path.Combine(dir, Path.GetFileName(f)), true);
        return dll;
    }

    /// <summary>
    /// What register.ps1 does last (scripts/gateway-pointer-write.ps1): a WHOLE-FILE swap of
    /// current.txt naming the new build. The content AND its write time are set on a temp file and
    /// moved over current.txt in one step, so the watcher sees the old registration or the new one,
    /// never a half. Written in place (content, then the time), a poll between the two read a first
    /// stamp and the time a second one: TWO registrations of one build, two swaps, an extra child
    /// (a CI run, 2026-12-05, StarvationTests saw 4 live children for 3 registrations).
    /// </summary>
    public void Register(string build) =>
        // Two writes in the same clock tick must still read as two registrations.
        SwapPointer(PointerPath, Dll(build), DateTime.UtcNow.AddMilliseconds(Interlocked.Increment(ref _stampTick)));

    /// <summary>
    /// gateway-pointer-write.ps1's swap, with the write time chosen: current.txt.tmp gets the content
    /// and the time, then File.Move (first registration) or File.Replace (after) puts it in place in
    /// one step. A front's poll never refuses it: the reader shares Delete, and File.Replace lands
    /// over a file held that way (checked 2026-12-05; File.Move with overwrite does NOT, it throws
    /// UnauthorizedAccessException). Something holding current.txt WITHOUT delete-sharing (an
    /// editor, a scanner) does refuse it, so like the script it retries by attempt count, and like
    /// the script it never leaves the .tmp behind.
    ///
    /// WHOLE OR NOT AT ALL, CHECKED ON EVERY CALL: until that one step, current.txt must still be the
    /// previous registration, byte for byte and to the tick. The in-place write (content, then the
    /// time) gave a poll between the two a stamp nobody registered, and the front swapped twice for
    /// one registration. It is refused here, so every test that registers pins it.
    /// </summary>
    public static void SwapPointer(string pointer, string dll, DateTime writtenUtc)
    {
        var tmp = pointer + ".tmp";
        var before = PointerNow(pointer);
        try
        {
            for (var attempt = 1; ; attempt++)
            {
                try
                {
                    File.WriteAllText(tmp, dll + "\n");
                    File.SetLastWriteTimeUtc(tmp, writtenUtc);
                    if (PointerNow(pointer) != before)
                        throw new InvalidOperationException("current.txt changed before its swap: a registration must reach it in ONE whole-file step");
                    if (before is null) File.Move(tmp, pointer);
                    else File.Replace(tmp, pointer, null);
                    return;
                }
                catch (Exception ex) when (attempt < 200 && ex is IOException or UnauthorizedAccessException)
                {
                    Thread.Sleep(1);
                }
            }
        }
        finally
        {
            try { File.Delete(tmp); } catch (Exception) { /* a test's root is deleted whole at dispose */ }
        }
    }

    /// <summary>current.txt's content and write time, or null when there is none yet.</summary>
    private static (string Text, DateTime WrittenUtc)? PointerNow(string pointer) =>
        File.Exists(pointer) ? (File.ReadAllText(pointer), File.GetLastWriteTimeUtc(pointer)) : null;

    /// <summary>
    /// SYNCHRONOUS on purpose: an async write to an anonymous pipe is a pool thread blocked in a
    /// synchronous one, and a starved pool then delayed the test's own client, not the front.
    /// </summary>
    public void Send(JsonObject msg) => SendRaw(msg.ToJsonString(Relay.WriteOptions));

    public void SendRaw(string line)
    {
        lock (_sendLock) _clientWriter.WriteLine(line);
    }

    public Task SendAsync(JsonObject msg)
    {
        Send(msg);
        return Task.CompletedTask;
    }

    public Task SendRawAsync(string line)
    {
        SendRaw(line);
        return Task.CompletedTask;
    }

    public static int NewId() => Interlocked.Increment(ref s_ids);

    public static JsonObject Request(int id, string method, JsonNode? @params = null) =>
        new() { ["jsonrpc"] = "2.0", ["id"] = id, ["method"] = method, ["params"] = @params };

    public static JsonObject Call(int id, string tool, JsonObject? args = null) =>
        Request(id, "tools/call", new JsonObject { ["name"] = tool, ["arguments"] = args ?? [] });

    public static JsonObject Cancel(int id) => new()
    {
        ["jsonrpc"] = "2.0", ["method"] = "notifications/cancelled", ["params"] = new JsonObject { ["requestId"] = id },
    };

    public async Task InitializeAsync()
    {
        await InitializeRequestOnlyAsync();
        SendInitialized();
    }

    /// <summary>The client's initialize and its answer, WITHOUT notifications/initialized yet.</summary>
    public async Task InitializeRequestOnlyAsync()
    {
        Send(Request(1, "initialize", new JsonObject
        {
            ["protocolVersion"] = "2025-06-18",
            ["capabilities"] = new JsonObject(),
            ["clientInfo"] = new JsonObject { ["name"] = "test", ["version"] = "0" },
        }));
        await ResponseAsync(1);
    }

    public void SendInitialized() => Send(new JsonObject { ["jsonrpc"] = "2.0", ["method"] = "notifications/initialized" });

    /// <summary>Every received message, parsed.</summary>
    public List<JsonObject> All() => Received.Select(l => (JsonObject)JsonNode.Parse(l, null, Relay.ParseOptions)!).ToList();

    public async Task<JsonObject> WaitForAsync(Func<JsonObject, bool> match, TimeSpan? timeout = null, string what = "message")
    {
        var sw = Stopwatch.StartNew();
        var limit = timeout ?? TimeSpan.FromSeconds(30);
        while (sw.Elapsed < limit)
        {
            var hit = All().FirstOrDefault(match);
            if (hit is not null) return hit;
            await Task.Delay(10);
        }
        throw new TimeoutException("no " + what + " within " + limit + Diagnose());
    }

    /// <summary>Everything a failure needs to NAME its cause: messages, relay log, children's state.</summary>
    public string Diagnose()
    {
        var sb = new StringBuilder();
        sb.Append(". Received: ").Append(string.Join(" | ", Received));
        sb.Append(" Log: ").Append(string.Join(" | ", Log));
        sb.Append(" Active pid: ").Append(Relay.ActivePid?.ToString() ?? "none").Append(", live: ").Append(Relay.LiveChildren);
        if (InProc is not null)
            foreach (var c in InProc.Launched)
                sb.Append(" [child ").Append(c.Pid).Append(' ').Append(c.Build).Append(c.Exited.IsCompleted ? " exited" : " alive")
                  .Append(" saw ").Append(c.Seen.Count).Append(']');
        return sb.ToString();
    }

    public async Task<bool> NoMessageAsync(Func<JsonObject, bool> match, TimeSpan within)
    {
        await Task.Delay(within);
        return !All().Any(match);
    }

    public static bool IsResponse(JsonObject m, int id) =>
        m["method"] is null && m["id"] is JsonValue v && v.TryGetValue<int>(out var i) && i == id;

    public Task<JsonObject> ResponseAsync(int id, TimeSpan? timeout = null) =>
        WaitForAsync(m => IsResponse(m, id), timeout, "response to id " + id);

    public static string TextOf(JsonObject resp) => (string?)resp["result"]?["content"]?[0]?["text"] ?? "(error: " + resp["error"]?["message"] + ")";

    public async Task<string> CallAsync(string tool, JsonObject? args = null, TimeSpan? timeout = null)
    {
        var id = NewId();
        await SendAsync(Call(id, tool, args));
        return TextOf(await ResponseAsync(id, timeout));
    }

    public int ListChangedCount() => All().Count(m => (string?)m["method"] == "notifications/tools/list_changed");

    public async Task WaitServingAsync(string build, TimeSpan? timeout = null)
    {
        var sw = Stopwatch.StartNew();
        var limit = timeout ?? TimeSpan.FromSeconds(30);
        while (sw.Elapsed < limit)
        {
            if (Relay.ActiveDll is { } d && Path.GetFileName(Path.GetDirectoryName(d)) == build) return;
            await Task.Delay(10);
        }
        throw new TimeoutException("never served " + build + Diagnose());
    }

    public async Task WaitUntilAsync(Func<bool> cond, string what, TimeSpan? timeout = null)
    {
        var sw = Stopwatch.StartNew();
        var limit = timeout ?? TimeSpan.FromSeconds(30);
        while (sw.Elapsed < limit)
        {
            if (cond()) return;
            await Task.Delay(10);
        }
        throw new TimeoutException("never: " + what + Diagnose());
    }

    /// <summary>
    /// FAKE CLOCK ONLY. Moves the relay's clock <paramref name="step"/> at a time until
    /// <paramref name="cond"/> holds, and NEVER more than <paramref name="cap"/> in all. That cap is
    /// the ordering guarantee: a window the test needs NOT to expire meanwhile (a probation, an exit
    /// grace, a child's DieAfterList) is chosen longer than the cap, so it cannot expire however slow
    /// the machine is -- the clock only moves here. Load can only cost real time, bounded by
    /// <paramref name="patience"/>; past the cap the effects of the last step still get that time.
    /// </summary>
    public async Task AdvanceUntilAsync(Func<bool> cond, string what, TimeSpan cap, TimeSpan? step = null, TimeSpan? patience = null)
    {
        var clock = Clock ?? throw new InvalidOperationException("AdvanceUntilAsync needs a harness built with a FakeTimeProvider");
        // Default: 200 steps to the cap, never finer than a watcher poll. Only the CAP orders
        // anything, so a coarser step is never less safe -- just fewer round trips.
        var by = step ?? (cap / 200 > Options.PollInterval ? cap / 200 : Options.PollInterval);
        var limit = patience ?? TimeSpan.FromSeconds(60);
        var sw = Stopwatch.StartNew();
        var moved = TimeSpan.Zero;
        while (!cond())
        {
            if (sw.Elapsed >= limit)
                throw new TimeoutException("never: " + what + " (clock moved " + moved + " of its cap " + cap + ")" + Diagnose());
            if (moved + by <= cap)
            {
                clock.Advance(by);
                moved += by;
            }
            await Task.Delay(10);
        }
    }

    /// <summary>
    /// FAKE CLOCK ONLY. Proves the watcher made <paramref name="n"/> full decisions with the clock
    /// moved: a heartbeat stamped at or after each advance is a tick that STARTED after it, and the
    /// watcher is one sequential loop, so the next one proves the previous tick FINISHED. The clock
    /// moves <paramref name="cap"/> at most IN ALL (each of the n+1 rounds gets its share), so a
    /// window longer than it stays open however slowly the watcher stamps its heartbeats.
    /// </summary>
    public async Task WatcherTicksAsync(int n, TimeSpan cap)
    {
        var clock = Clock ?? throw new InvalidOperationException("WatcherTicksAsync needs a harness built with a FakeTimeProvider");
        var step = Options.PollInterval > Options.Heartbeat ? Options.PollInterval : Options.Heartbeat;
        var share = cap / (n + 1);
        if (share < step) throw new ArgumentException("cap " + cap + " leaves less than one heartbeat (" + step + ") per tick", nameof(cap));
        for (var i = 0; i <= n; i++)
        {
            var at = clock.GetUtcNow().UtcDateTime + step;
            await AdvanceUntilAsync(() => Sink.History().Any(s => s.WatcherTick >= at), "watcher tick " + i + " at " + at.ToString("HH:mm:ss.fff"),
                cap: share, step: step);
        }
    }

    /// <summary>Client closes stdin, as a session ending does. Returns the front's exit code.</summary>
    public async Task<int> CloseClientAsync(TimeSpan? limit = null)
    {
        _clientWriter.Dispose();
        return await _run.WaitAsync(limit ?? TimeSpan.FromSeconds(30));
    }

    public async ValueTask DisposeAsync()
    {
        Interlocked.Decrement(ref s_open);
        try { _clientWriter.Dispose(); } catch (ObjectDisposedException) { }
        try { await _run.WaitAsync(TimeSpan.FromSeconds(30)); } catch (Exception) { }
        // The relay's client writer is OURS to close: until it is, the reader never sees EOF.
        try { _frontOut.Dispose(); } catch (Exception) { }
        try { _frontIn.Dispose(); } catch (Exception) { }
        try { await _reader.WaitAsync(TimeSpan.FromSeconds(5)); } catch (Exception) { }
        _toFront.Dispose();
        _fromFront.Dispose();
        for (var i = 0; i < 20 && Directory.Exists(Root); i++)
        {
            try { Directory.Delete(Root, true); }
            catch (Exception) { await Task.Delay(100); }   // a child just exiting still holds its DLL
        }
    }
}

internal sealed class MemorySink : IFrontStateSink
{
    private readonly object _lock = new();
    public List<string> Writes { get; } = [];
    public bool Removed { get; private set; }

    public void Write(FrontState state)
    {
        lock (_lock) Writes.Add(System.Text.Json.JsonSerializer.Serialize(state));
    }

    public void Remove() => Removed = true;

    /// <summary>Every state written so far, oldest first.</summary>
    public List<FrontState> History()
    {
        lock (_lock) return Writes.Select(w => System.Text.Json.JsonSerializer.Deserialize<FrontState>(w)!).ToList();
    }

    public FrontState? Last
    {
        get
        {
            lock (_lock) return Writes.Count == 0 ? null : System.Text.Json.JsonSerializer.Deserialize<FrontState>(Writes[^1]);
        }
    }
}

/// <summary>A sink that throws on every call: telemetry failures must never reach the session.</summary>
internal sealed class ThrowingSink : IFrontStateSink
{
    public int Attempts;
    public void Write(FrontState state)
    {
        Interlocked.Increment(ref Attempts);
        throw new InvalidOperationException("sink exploded");
    }

    public void Remove() => throw new IOException("sink exploded on remove");
}
