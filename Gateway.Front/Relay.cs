using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Channels;

namespace Mcp.Gateway.Front;

/// <summary>
/// The front's relay: owns the client's stdio for the whole session and serves it through a
/// child gateway that can be REPLACED while the session lives.
///
/// THE SWAP (the pattern of mcpmon / reloaderoo -- capture initialize, replay it to the new
/// process, emit notifications/tools/list_changed -- with changes those tools do not make,
/// README "Self-refresh"):
///   1. MAKE BEFORE BREAK. The new child is started, initialized with the session's own
///      initialize, and must LIST TOOLS (a non-empty tools/list) while the old one keeps serving.
///   2. PROBATION. After the switch the old child stays alive (idle) for ProbationWindow. A new
///      build that dies young in that window sends the session BACK to the old child (or, if that
///      is gone, the old DLL), and the build is marked bad: not retried until current.txt changes.
///   3. DRAIN. The old child keeps every request it already accepted and is closed only when they
///      are answered (or DrainTimeout passes, and then each gets an explicit error).
///   4. A NEW PATH AND A NEW ENV. The child is whatever current.txt names NOW, started with the env
///      rules of ChildEnvironment -- not the same command line again.
/// A swap that fails before the switch kills only the NEW child; the old one never stopped serving.
///
/// THE CLIENT READ LOOP NEVER WAITS ON ROUTING. Lines go into an inbox; one dispatcher routes them
/// in order. With no child, requests are PARKED (in order, with a deadline that answers them with
/// an error), pings are answered by the front, cancels remove what they cancel -- so stdin is
/// always being read and a session close exits at once in every state (review 2026-11-14: one
/// parked request used to hold EOF for up to 90s, and the client then hard-killed the front).
///
/// ROUTING. Client request ids are remembered per child, so a response, a notifications/cancelled
/// and a drain all find the right one. Requests a CHILD sends to the client (sampling, roots,
/// elicitation) get a front-unique id, because two children can both use id 0.
///
/// Files: Relay.cs (lifecycle, shared helpers), Relay.Client.cs (client -> children),
/// Relay.Children.cs (children -> client, a child's death), Relay.Swap.cs (watcher, swap, drain).
/// </summary>
public sealed partial class Relay
{
    private sealed class Child(IChildConnection conn, int gen, string build, DateTime started)
    {
        public IChildConnection Conn { get; } = conn;
        public int Gen { get; } = gen;
        public string Build { get; } = build;

        /// <summary>Client request ids this child owes an answer.</summary>
        public HashSet<string> Pending { get; } = [];

        /// <summary>Requests the FRONT sent this child (replayed initialize, the tools/list probe).</summary>
        public Dictionary<string, TaskCompletionSource<JsonObject>> Waiters { get; } = [];

        public TaskCompletionSource Gone { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public bool Draining { get; set; }

        /// <summary>
        /// Its handshake is done (the session's first child, or a swap's committed one): only a ready
        /// child is sent anything the client sends. A child mid-handshake gets nothing else before
        /// its initialize and its probe (review 2026-11-14, third: 6a).
        /// </summary>
        public bool Ready { get; set; }
        public int DrainGen { get; set; }

        /// <summary>Set once a drain decided to close it: a probation fall-back may no longer revive it.</summary>
        public bool Closing { get; set; }

        public Task ReadLoop { get; set; } = Task.CompletedTask;
        public DateTime Started { get; } = started;

        /// <summary>
        /// Writes to its stdin not yet COMPLETED by the pipe (an abandoned, timed-out or cancelled
        /// write still counts until it really ends). Non-zero at session close = it stopped reading:
        /// killed at once, never waited on (WriteChildAsync).
        /// </summary>
        public int WritesInFlight;

        /// <summary>
        /// A write to its stdin ENDED WITHOUT COMPLETING (cancelled, faulted, or abandoned on the
        /// write timeout). Its input is broken -- a partial line may sit in the pipe -- and it
        /// stopped reading. Session close kills it at once. Needed besides WritesInFlight: the
        /// session close cancels the token FIRST, and an overlapped pipe write honours it, so the
        /// count is already back to 0 by the time the children are shut down.
        /// </summary>
        public volatile bool InputBroken;
    }

    /// <summary>A client message that arrived while no child was serving, kept in arrival order.</summary>
    private sealed record Parked(string Line, string? Key, JsonNode? Id, string? Method, JsonNode? Params, DateTime Deadline);

    /// <summary>A registered swap whose new child is on probation: the way back if it dies young.</summary>
    private sealed record Probation(Child Fresh, Child? Old, string OldDll, string? OldStamp, string? NewStamp, DateTime Until);

    internal static readonly JsonDocumentOptions ParseOptions = new() { MaxDepth = 4096 };
    internal static readonly JsonSerializerOptions WriteOptions = new() { MaxDepth = 4096 };

    private readonly TextReader _clientIn;
    private readonly TextWriter _clientOut;
    private readonly IChildLauncher _launcher;
    private readonly Func<SpawnKind, (Dictionary<string, string> Env, EnvReport Report)> _envFactory;
    private readonly Func<PointerReading> _readPointer;
    private readonly string _fallbackDll;
    private readonly IFrontStateSink _sink;
    private readonly FrontState _state;
    private readonly Action<string> _log;
    private readonly RelayOptions _opt;

    /// <summary>
    /// EVERY deadline, delay, timer and elapsed-time read of the relay goes through this clock:
    /// TimeProvider.System in production (the same DateTime.UtcNow, Stopwatch and timers as
    /// before), a FakeTimeProvider in tests, so a probation, backoff, drain or heartbeat window is
    /// crossed when the TEST moves the clock and never because a loaded runner was slow.
    /// </summary>
    private readonly TimeProvider _time;

    private readonly object _lock = new();
    private readonly SemaphoreSlim _outLock = new(1, 1);
    private readonly SemaphoreSlim _routeLock = new(1, 1);
    private readonly SemaphoreSlim _swapLock = new(1, 1);
    private readonly SemaphoreSlim _wake = new(0, int.MaxValue);
    private readonly Dictionary<string, Child> _owner = [];
    private readonly Dictionary<string, (Child Child, JsonNode? Id)> _serverReqs = [];
    private readonly List<Child> _live = [];
    private readonly List<Parked> _parked = [];
    private Child? _active;
    private TaskCompletionSource _activeChanged = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int _gen;
    private long _serverReqSeq;

    private JsonNode? _initParams;
    private string? _initKey;
    private bool _initializedSeen;
    private string? _negotiatedProtocol;
    private JsonObject? _sessionInit;

    private string _targetDll;

    /// <summary>
    /// _targetDll has SERVED this session (first start, a committed swap, a probation fall-back):
    /// it is the way back when no child serves (TickAsync). False only before anything served.
    /// </summary>
    private bool _targetProven;
    private string? _servedStamp;
    private string? _failedStamp;
    private string? _badStamp;
    private Probation? _probation;
    /// <summary>When a refused registration (_failedStamp) may be tried again.</summary>
    private DateTime _nextRetry = DateTime.MinValue;

    /// <summary>When the way back (_targetDll) may be respawned again after a young death or a failed respawn.</summary>
    private DateTime _nextRespawn = DateTime.MinValue;
    private readonly object _persistLock = new();
    private DateTime _lastBeat = DateTime.MinValue;
    private volatile bool _shutdown;

    public Relay(TextReader clientIn, TextWriter clientOut, IChildLauncher launcher,
        Func<SpawnKind, (Dictionary<string, string> Env, EnvReport Report)> envFactory, Func<PointerReading> readPointer,
        string fallbackDll, IFrontStateSink sink, FrontState state, Action<string> log, RelayOptions? options = null,
        TimeProvider? time = null)
    {
        _clientIn = clientIn;
        _clientOut = clientOut;
        _launcher = launcher;
        _envFactory = envFactory;
        _readPointer = readPointer;
        _fallbackDll = fallbackDll;
        _targetDll = fallbackDll;
        _sink = sink;
        _state = state;
        _log = log;
        _opt = options ?? new RelayOptions();
        _time = time ?? TimeProvider.System;
    }

    /// <summary>The pid of the child serving new requests (tests, diagnostics).</summary>
    public int? ActivePid { get { lock (_lock) return _active?.Conn.Pid; } }

    public string? ActiveDll { get { lock (_lock) return _active?.Conn.Dll; } }

    public int LiveChildren { get { lock (_lock) return _live.Count; } }

    /// <summary>
    /// TESTS ONLY: runs at the start of every watcher tick. Lets a test throw the one exception
    /// nothing in a tick is known to throw, to prove the watcher survives it (WatchAsync).
    /// </summary>
    internal Action? TickHook { get; set; }

    /// <summary>Runs until the client closes stdin. Returns the process exit code.</summary>
    public async Task<int> RunAsync(CancellationToken ct = default)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var first = SafeReadPointer();
        var dll = first.Dll ?? _fallbackDll;
        if (first.Error is not null) _log("pointer: " + first.Error + "; serving " + dll);
        _targetDll = dll;
        // No child at all is not a reason to drop the session: the watcher keeps retrying, and
        // every request in the meantime is parked, then answered by a child or with an error.
        StartFirst(dll, first);

        var inbox = Channel.CreateUnbounded<string>(new UnboundedChannelOptions { SingleReader = true, SingleWriter = true });
        var dispatcher = Task.Run(() => DispatchAsync(inbox.Reader, cts.Token), CancellationToken.None);
        var watcher = Task.Run(() => WatchAsync(cts.Token), CancellationToken.None);
        var reaper = Task.Run(() => ReapParkedAsync(cts.Token), CancellationToken.None);
        // The client's stdin is read on a DEDICATED thread: a synchronous pipe behind ReadLineAsync
        // parks a pool thread for the whole session (finding 4, ProcessChild).
        var eof = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        new Thread(() =>
        {
            try
            {
                string? line;
                while ((line = _clientIn.ReadLine()) is not null)
                {
                    if (!string.IsNullOrWhiteSpace(line)) inbox.Writer.TryWrite(line);
                }
            }
            catch (Exception) { /* a broken or closed stdin is the session's end, like EOF */ }
            eof.TrySetResult();
        }) { IsBackground = true, Name = "gwf-client-stdin" }.Start();
        await Task.WhenAny(eof.Task, Task.Delay(Timeout.Infinite, cts.Token)).ConfigureAwait(false);

        // Session over. What the client wrote just before closing still goes out if the dispatcher
        // can take it at once; nothing is allowed to hold the exit.
        inbox.Writer.TryComplete();
        await Task.WhenAny(dispatcher, Delay(_opt.ShutdownFlush)).ConfigureAwait(false);
        _shutdown = true;
        await cts.CancelAsync().ConfigureAwait(false);
        try { await Task.WhenAll(dispatcher, watcher, reaper).WaitAsync(TimeSpan.FromSeconds(2), _time).ConfigureAwait(false); }
        catch (Exception) { /* each loop ends on cancel; a stuck one must not hold the exit */ }
        await ShutdownChildrenAsync().ConfigureAwait(false);
        try { _sink.Remove(); } catch (Exception) { /* pruned by the next front */ }
        return 0;
    }

    /// <summary>Swap to whatever current.txt names now, regardless of the stamp. Tests and retries.</summary>
    public Task<bool> SwapNowAsync(string reason)
    {
        var r = SafeReadPointer();
        return SwapAsync(reason, r.Dll ?? _targetDll, r.Error is null ? r.Stamp : null, SpawnKind.Registered, CancellationToken.None);
    }

    // ------------------------------------------------------------------ shared helpers

    /// <summary>The relay's wall clock (TimeProvider.System: exactly DateTime.UtcNow).</summary>
    private DateTime UtcNow => _time.GetUtcNow().UtcDateTime;

    /// <summary>Task.Delay on the relay's clock.</summary>
    private Task Delay(TimeSpan delay, CancellationToken ct = default) => Task.Delay(delay, _time, ct);

    /// <summary>
    /// SemaphoreSlim.WaitAsync(timeout, ct) with the timeout on the relay's clock: true = entered,
    /// false = timed out, OperationCanceledException = <paramref name="ct"/>. The timeout cancels
    /// the wait (so a timed-out wait never takes a later release), and is not thrown.
    /// </summary>
    private async Task<bool> WaitAsync(SemaphoreSlim s, TimeSpan timeout, CancellationToken ct = default)
    {
        if (s.Wait(0)) return true;
        using var timedOut = new CancellationTokenSource(timeout, _time);
        using var either = CancellationTokenSource.CreateLinkedTokenSource(ct, timedOut.Token);
        var wait = s.WaitAsync(either.Token);
        await wait.ConfigureAwait(ConfigureAwaitOptions.SuppressThrowing);
        if (wait.IsCompletedSuccessfully) return true;
        ct.ThrowIfCancellationRequested();
        return false;
    }

    private PointerReading SafeReadPointer()
    {
        try { return _readPointer(); }
        catch (Exception ex) { return new PointerReading(null, DateTime.MinValue, "pointer read threw " + ex.GetType().Name); }
    }

    private static JsonObject? ParseObject(string line)
    {
        try { return JsonNode.Parse(line, null, ParseOptions) as JsonObject; }
        catch (JsonException) { return null; }
    }

    private static string Json(JsonNode node) => node.ToJsonString(WriteOptions);

    /// <summary>A JSON-RPC id as a dictionary key: its JSON text, so 1 and "1" stay distinct.</summary>
    private static string Key(JsonNode? id) => id?.ToJsonString(WriteOptions) ?? "null";

    private void Signal()
    {
        var prev = _activeChanged;
        _activeChanged = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        prev.TrySetResult();
    }

    /// <summary>Caller holds _lock.</summary>
    private void RecordServing(Child c, EnvReport? report)
    {
        _state.ChildPid = c.Conn.Pid;
        _state.ChildDll = c.Conn.Dll;
        _state.ChildBuild = c.Build;
        if (report is null) return;
        _state.EnvReloaded = report.Reloaded;
        _state.EnvKept = report.Kept;
        _state.EnvUnset = report.Unset;
        _state.EnvPinned = report.Pinned;
    }

    /// <summary>Caller holds _lock.</summary>
    private void RecordDraining()
    {
        var draining = _live.Where(x => x.Draining).ToList();
        _state.Draining = draining.Count;
        _state.DrainingDlls = [.. draining.Select(x => x.Conn.Dll).Distinct(StringComparer.OrdinalIgnoreCase)];
    }

    /// <summary>Caller holds _lock. The next attempt time on the escalating backoff.</summary>
    private DateTime Backoff()
    {
        var i = Math.Min(Math.Max(_state.ConsecutiveFailures - 1, 0), _opt.RetryBackoff.Count - 1);
        return UtcNow + _opt.RetryBackoff[i];
    }

    /// <summary>
    /// A failed start or swap. A failed RESPAWN of the way back backs the respawn off and leaves a
    /// refused registration's stamp and backoff alone: they are separate retries (TickAsync).
    /// </summary>
    private void RecordFailure(string reason, string? from, string to, string error, string? stamp, SpawnKind kind)
    {
        lock (_lock)
        {
            _state.SwapsFailed++;
            _state.ConsecutiveFailures++;
            _state.LastSwap = new SwapRecord(UtcNow, reason, from, to, "failed", error);
            if (kind == SpawnKind.Respawn) _nextRespawn = Backoff();
            else
            {
                _nextRetry = Backoff();
                _failedStamp = stamp;
            }
        }
        Persist();
    }

    /// <summary>
    /// Telemetry must never take the session down: a failed write is logged and dropped. The state
    /// is SNAPSHOT under _lock and written outside it -- a state file on a stalled disk must not
    /// hold routing, which takes _lock on every message (review 2026-11-14, third: 6c). The
    /// persist lock keeps the writes in snapshot order.
    /// </summary>
    private void Persist()
    {
        try
        {
            lock (_persistLock)
            {
                FrontState snap;
                lock (_lock) snap = _state.Snapshot();
                _sink.Write(snap);
            }
        }
        catch (Exception ex)
        {
            _log("state not written (" + ex.GetType().Name + "); the session is unaffected");
        }
    }

    /// <summary>A write to a child's stdin that did not complete within ChildWriteTimeout: the child was killed.</summary>
    private sealed class ChildHungException(string message) : IOException(message);

    /// <summary>
    /// The ONE way bytes reach a child's stdin. Bounded: a child that stopped reading cannot hold
    /// the caller (the dispatcher holds the routing lock while it writes) for longer than
    /// ChildWriteTimeout. THE CLOCK COUNTS ONLY WHILE A WRITE IS IN THE PIPE (IChildConnection.
    /// WriteRunningFor -- this one, or the one ahead of it on the same stdin): a write that waited
    /// for a thread, or queued behind a slow but moving write, is never taken for a hung child
    /// (review 2026-11-14, third: finding 4 -- the clock used to start when a Task.Run was QUEUED,
    /// and a starved pool could get a healthy child killed). The write itself is queued, never
    /// cancelled once in the pipe, and the child is KILLED on the timeout -- which is also what
    /// ends that write (the pipe breaks). Throws ChildHungException (an IOException) on it.
    /// </summary>
    private async Task WriteChildAsync(Child c, string line, CancellationToken ct)
    {
        Interlocked.Increment(ref c.WritesInFlight);
        var queued = _time.GetTimestamp();
        Task write;
        try { write = c.Conn.WriteLineAsync(line, ct); }   // queues; never blocks (IChildConnection)
        catch (Exception ex) { write = Task.FromException(ex); }
        // Counted down when the write REALLY ends, not when we stop waiting for it.
        // Broken BEFORE the count drops, so a reader of both never sees "nothing in flight, intact".
        _ = write.ContinueWith(t =>
            {
                _ = t.Exception;
                if (!t.IsCompletedSuccessfully) c.InputBroken = true;
                Interlocked.Decrement(ref c.WritesInFlight);
            },
            CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);
        while (!write.IsCompleted)
        {
            var running = c.Conn.WriteRunningFor;
            if (running >= _opt.ChildWriteTimeout)
            {
                c.InputBroken = true;
                // The CALLER kills it (KillHung), after it has claimed the request it was writing:
                // killing first would let the death handler answer that request with a vaguer error.
                throw new ChildHungException(_opt.ProductName + " child (pid " + c.Conn.Pid + ") stopped reading its input and was stopped (a write sat in its pipe " +
                                             (int)running.Value.TotalSeconds + "s; queued " + (int)_time.GetElapsedTime(queued).TotalSeconds + "s ago)");
            }
            var wait = _opt.ChildWriteTimeout - (running ?? TimeSpan.Zero);
            await Task.WhenAny(write, Delay(wait < TimeSpan.FromMilliseconds(5) ? TimeSpan.FromMilliseconds(5) : wait, ct)).ConfigureAwait(false);
            if (ct.IsCancellationRequested && !write.IsCompletedSuccessfully)
            {
                c.InputBroken = true;
                throw new OperationCanceledException(ct);
            }
        }
        await write.ConfigureAwait(false);
    }

    /// <summary>A child a write timed out on is GONE: killed (its read loop then sees EOF and OnChildGone runs).</summary>
    private void KillHung(Child c)
    {
        _log("child pid " + c.Conn.Pid + " did not take a write within " + _opt.ChildWriteTimeout.TotalSeconds +
             "s (it stopped reading its input); killing it");
        c.Conn.Kill();
    }

    private async Task RespondErrorAsync(JsonNode? id, string message, CancellationToken ct)
    {
        var resp = new JsonObject
        {
            ["jsonrpc"] = "2.0",
            ["id"] = id?.DeepClone(),
            ["error"] = new JsonObject { ["code"] = -32603, ["message"] = message },
        };
        await WriteClientAsync(Json(resp), ct).ConfigureAwait(false);
    }

    private async Task WriteClientAsync(string line, CancellationToken ct = default)
    {
        await _outLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            await _clientOut.WriteAsync((line + "\n").AsMemory(), ct).ConfigureAwait(false);
            await _clientOut.FlushAsync(ct).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException) { _shutdown = true; }
        finally { _outLock.Release(); }
    }
}
