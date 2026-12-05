using System.Text.Json.Nodes;

namespace Mcp.Gateway.Front;

/// <summary>The watcher, the swap (handshake, probe, probation), the drain, and shutdown.</summary>
public sealed partial class Relay
{
    private sealed class SwapRefusedException(string message) : Exception(message);

    private void StartFirst(string dll, PointerReading reading)
    {
        try
        {
            var (env, report) = _envFactory(SpawnKind.Start);
            var c = Launch(dll, env);
            lock (_lock)
            {
                c.Ready = true;   // the session's own first child: the client's initialize goes to it
                _active = c;
                _targetProven = true;
                Signal();
                RecordServing(c, report);
                _servedStamp = reading.Error is null ? reading.Stamp : null;
            }
            Persist();
        }
        catch (Exception ex)
        {
            RecordFailure("start", null, GatewayPointer.BuildOf(dll), ex.Message, reading.Error is null ? reading.Stamp : null, SpawnKind.Start);
            _log("first child did not start (" + ex.Message + "); the watcher keeps trying");
        }
    }

    private Child Launch(string dll, IReadOnlyDictionary<string, string> env)
    {
        var conn = _launcher.Launch(dll, env);
        var c = new Child(conn, Interlocked.Increment(ref _gen), GatewayPointer.BuildOf(dll), UtcNow);
        bool late;
        lock (_lock)
        {
            late = _shutdown;
            if (!late) _live.Add(c);
        }
        if (late)
        {
            // The session ended while this child was starting: it never joins, so nothing leaks.
            conn.Kill();
            _ = conn.DisposeAsync();
            throw new OperationCanceledException("session ended during a child start");
        }
        c.ReadLoop = Task.Run(() => ChildReadLoopAsync(c));
        return c;
    }

    /// <summary>
    /// The swap watcher. One unexpected exception must not end every future swap silently: each
    /// tick is guarded, counted in the state file (watcher_errors), and the loop goes on. Its
    /// heartbeat (watcher_tick) lets the census see a watcher that stopped anyway.
    /// </summary>
    private async Task WatchAsync(CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await WaitAsync(_wake, _opt.PollInterval, ct).ConfigureAwait(false);
                if (_shutdown) return;
                Beat();
                TickHook?.Invoke();
                await TickAsync(ct).ConfigureAwait(false);
                // A flush that found routing busy left messages parked behind a live child.
                await FlushParkedAsync().ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested || _shutdown)
            {
                return;
            }
            catch (Exception ex)
            {
                _log("watcher error (" + ex.GetType().Name + ": " + ex.Message + "); still watching");
                lock (_lock)
                {
                    _state.WatcherErrors++;
                    _state.WatcherLastError = ex.GetType().Name + ": " + ex.Message;
                }
                Persist();
                try { await Delay(_opt.PollInterval, ct).ConfigureAwait(false); }
                catch (OperationCanceledException) { return; }
            }
        }
    }

    private void Beat()
    {
        var now = UtcNow;
        lock (_lock) _state.WatcherTick = now;
        if (now - _lastBeat < _opt.Heartbeat) return;
        _lastBeat = now;
        Persist();
    }

    /// <summary>
    /// One watcher decision. A NEW registration is tried at once. With NO CHILD, the way back -- the
    /// last build that served this session (_targetDll, _targetProven) -- is respawned FIRST, on its
    /// own backoff; a registration this session already refused is retried only on ITS backoff,
    /// behind a serving child (review 2026-11-14, third: blocker 1 -- a refused registration was
    /// retried forever while the proven build was never respawned, and the session had no tools).
    /// A way back whose DLL is gone is reported (proven_missing), never launched, never looped on.
    /// </summary>
    private async Task TickAsync(CancellationToken ct)
    {
        var reading = SafeReadPointer();
        NotePointerRead(reading);
        bool noChild, proven, initDead;
        string? served, failed, bad;
        string target;
        DateTime nextRetry, nextRespawn;
        lock (_lock)
        {
            noChild = _active is null;
            target = _targetDll;
            proven = _targetProven;
            served = _servedStamp;
            failed = _failedStamp;
            bad = _badStamp;
            nextRetry = _nextRetry;
            nextRespawn = _nextRespawn;
            initDead = _state.SessionInitFailed is not null;
        }
        // The session's own initialize died with its child, unanswered: the client got an error and
        // will never send notifications/initialized, so no child can be handshaken for it. Nothing
        // is spawned until the client sends a NEW initialize (RouteRequestAsync clears this) --
        // spawning would replay a dead handshake and wait InitTimeout for the client, forever
        // (review 2026-11-14, fourth: 2). The state file says why (session_init_failed).
        if (noChild && initDead) return;
        var changed = reading.Error is null && reading.Stamp != served && reading.Stamp != bad;
        if (!changed && !noChild) return;
        if (changed && reading.Stamp != failed)
        {
            await SwapAsync("registered", reading.Dll!, reading.Stamp, SpawnKind.Registered, ct).ConfigureAwait(false);
            return;
        }
        var now = UtcNow;
        if (noChild && (proven || !changed))
        {
            if (File.Exists(target))
            {
                if (now >= nextRespawn)
                {
                    await SwapAsync("respawn", target, served, SpawnKind.Respawn, ct).ConfigureAwait(false);
                    return;
                }
                // The proven build is in its backoff (its respawns are failing). A refused
                // registration still pending gets its own turn once ITS backoff has run, so the two
                // alternate; the proven build still goes first whenever both are due (review
                // 2026-11-14, fourth: 1 -- every proven respawn failing left the session with no
                // child until register.ps1 ran again).
                if (!changed) return;
            }
            else
            {
                NoteProvenMissing(target);
                if (!changed) return;   // nothing else on disk to run; the state file says why
            }
        }
        if (now < nextRetry) return;
        await SwapAsync("retry", reading.Dll!, reading.Stamp, SpawnKind.Registered, ct).ConfigureAwait(false);
    }

    /// <summary>
    /// A watcher read of current.txt that returned an error is NOT a quiet "nothing changed": it is
    /// counted, and a run of them is dated, in the state file (pointer_read_errors,
    /// pointer_unreadable_since -- the census pages an old run). It used to be dropped without a
    /// trace, so a front that could never read its pointer looked exactly like one with nothing to
    /// swap. Logged and persisted on the TRANSITIONS only (a new run, a new error, the recovery);
    /// the count rides the heartbeat's writes. A front with NO pointer has nothing to read: that is
    /// its install (said once at start), never a run of failures that grows forever.
    /// </summary>
    private void NotePointerRead(PointerReading r)
    {
        if (r.Error == GatewayPointer.NoPointer) return;
        bool transition;
        lock (_lock)
        {
            if (r.Error is null)
            {
                transition = _state.PointerUnreadableSince is not null;
                _state.PointerUnreadableSince = null;
            }
            else
            {
                _state.PointerReadErrors++;
                transition = _state.PointerUnreadableSince is null || _state.PointerLastError != r.Error;
                _state.PointerUnreadableSince ??= UtcNow;
                _state.PointerLastError = r.Error;
            }
        }
        if (!transition) return;
        _log(r.Error is null ? "pointer readable again" : "pointer read failed (" + r.Error + "); no registration can be seen until it reads");
        Persist();
    }

    /// <summary>The way back is gone from disk: said once in the state file (the census pages it) and the log.</summary>
    private void NoteProvenMissing(string dll)
    {
        lock (_lock)
        {
            if (_state.ProvenMissing == dll) return;
            _state.ProvenMissing = dll;
        }
        _log("no child is serving and the last proven build " + GatewayPointer.BuildOf(dll) + " is gone from disk (" + dll +
             "); not launched -- waiting for a registration that serves");
        Persist();
    }

    private async Task<bool> SwapAsync(string reason, string dll, string? stamp, SpawnKind kind, CancellationToken ct)
    {
        await _swapLock.WaitAsync(ct).ConfigureAwait(false);
        Child? old = null;
        Child? fresh = null;
        Probation? probation = null;
        bool announce;
        try
        {
            if (_shutdown) return false;
            JsonNode? initParams;
            bool initialized;
            string? protocol;
            lock (_lock)
            {
                old = _active;
                initParams = _initParams?.DeepClone();
                initialized = _initializedSeen;
                protocol = _negotiatedProtocol;
            }
            var toBuild = GatewayPointer.BuildOf(dll);
            EnvReport report;
            try
            {
                var (env, rep) = _envFactory(kind);
                report = rep;
                fresh = Launch(dll, env);
                JsonObject? initResult = null;
                var sentInit = false;
                var sentInitialized = false;
                var handshakeDeadline = UtcNow + _opt.InitTimeout;
                while (true)
                {
                    if (initParams is not null && !sentInit)
                    {
                        initResult = await InitializeFreshAsync(fresh, initParams, protocol, ct).ConfigureAwait(false);
                        sentInit = true;
                    }
                    if (sentInit && initialized && !sentInitialized)
                    {
                        await ProbeFreshAsync(fresh, ct).ConfigureAwait(false);
                        sentInitialized = true;
                    }
                    bool behind, waitInitialized;
                    lock (_lock)
                    {
                        if (fresh.Gone.Task.IsCompleted) throw new SwapRefusedException("new child exited before the switch");
                        // The session's notifications/initialized can sit PARKED: it arrived after its
                        // child died, with nothing serving, so it was never delivered and _initializedSeen
                        // is false. Parked messages flush only AFTER a switch, so waiting for it here
                        // waited out InitTimeout on every respawn, forever, and the session never got a
                        // child (CI run 43766942733, ConvergeTests.State3). At the head of the queue it is
                        // delivered NOW, to this handshake, which replays it in its probe -- exactly as it
                        // replays one the old child got. Anything parked behind it keeps its order.
                        if (sentInit && !_initializedSeen && _parked.Count > 0 && _parked[0].Method == "notifications/initialized")
                        {
                            var parkedInit = _parked[0];
                            _parked.RemoveAt(0);
                            NoteDelivered(parkedInit.Method, parkedInit.Params, parkedInit.Key);
                        }
                        // The session can move on DURING the handshake: its initialize or
                        // notifications/initialized went to the OLD child, the only one serving.
                        // The new one must not serve a session it was never told about: catch it up
                        // first (once each -- both only ever go from unset to set).
                        behind = (_initParams is not null && !sentInit) || (_initializedSeen && !sentInitialized);
                        // The session sent initialize but not yet notifications/initialized: the new
                        // child can be neither initialized nor PROBED (tools/list) yet, so it does not
                        // switch -- it waits for the session (review 2026-11-14, third: 6b, a swap in
                        // that window committed with no probe at all).
                        waitInitialized = !behind && sentInit && !_initializedSeen;
                        if (behind)
                        {
                            if (!sentInit) initParams = _initParams?.DeepClone();
                            initialized = _initializedSeen;
                            protocol = _negotiatedProtocol;
                        }
                        else if (!waitInitialized)
                        {
                            if (initResult is not null && _negotiatedProtocol is not null &&
                                (string?)initResult["protocolVersion"] != _negotiatedProtocol)
                                throw new SwapRefusedException("new child negotiated protocol " + (string?)initResult["protocolVersion"] +
                                                               ", the session is on " + _negotiatedProtocol);
                            // RE-READ the active child here, in the switch's own lock: during the
                            // handshake a probation fall-back may have revived the previous build and
                            // let the probationary one die. The child replaced NOW is the one that is
                            // drained (and is the way back) -- never the snapshot, which may be dead
                            // (review 2026-11-14: the dead build became fallback_dll and the revived
                            // one was left running, undrained, forever).
                            old = _active;
                            Commit(fresh, old, kind, reason, toBuild, stamp, dll, report, initResult, out probation);
                        }
                    }
                    if (waitInitialized)
                    {
                        if (UtcNow >= handshakeDeadline)
                            throw new SwapRefusedException("the session sent no notifications/initialized within " + _opt.InitTimeout.TotalSeconds +
                                                           "s, so the new child could not be probed");
                        await Delay(TimeSpan.FromMilliseconds(25), ct).ConfigureAwait(false);
                        continue;
                    }
                    if (!behind) break;
                }
                announce = sentInit;
            }
            catch (Exception ex) when (!(ex is OperationCanceledException && (ct.IsCancellationRequested || _shutdown)))
            {
                if (fresh is not null) await RetireFailedAsync(fresh).ConfigureAwait(false);
                RecordFailure(reason, old?.Build, toBuild, ex.Message, stamp, kind);
                Child? serving;
                lock (_lock) serving = _active;
                _log("swap to " + toBuild + " FAILED (" + ex.Message + "); " +
                     (serving is null ? "no child is serving" : "still serving " + serving.Build));
                return false;
            }
            Persist();
            _log("now serving " + toBuild + " (pid " + fresh!.Conn.Pid + ", " + reason + "); env reloaded: " +
                 string.Join(",", report.Reloaded) + (report.Unset.Count > 0 ? "; unset: " + string.Join(",", report.Unset) : "") +
                 (report.Pinned.Count > 0 ? "; pinned: " + string.Join(",", report.Pinned) : ""));
        }
        finally { _swapLock.Release(); }

        await FlushParkedAsync().ConfigureAwait(false);
        if (announce)
            await WriteClientAsync("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}").ConfigureAwait(false);
        var keepUntil = probation?.Until ?? DateTime.MinValue;
        if (old is not null)
        {
            int gen;
            lock (_lock) gen = old.DrainGen;
            _ = Task.Run(() => DrainAsync(old, gen, keepUntil));
        }
        if (probation is not null) _ = Task.Run(() => EndProbationAsync(probation));
        return true;
    }

    /// <summary>Caller holds _lock. The switch itself: <paramref name="old"/> is the child serving NOW.</summary>
    private void Commit(Child fresh, Child? old, SpawnKind kind, string reason, string toBuild, string? stamp, string dll,
        EnvReport report, JsonObject? initResult, out Probation? probation)
    {
        probation = null;
        // A registration landing while the previous one is still on probation must not make the
        // UNPROVEN child the way back: the fallback stays the last build that served past its
        // probation (stress run 2026-11-14: two registrations 75ms apart made a dying build its own
        // fallback, and the session crash-looped on it).
        if (kind == SpawnKind.Registered)
            probation = _probation is { } prev && !prev.Fresh.Gone.Task.IsCompleted && prev.Fresh == old
                ? new Probation(fresh, prev.Old, prev.OldDll, prev.OldStamp, stamp, UtcNow + _opt.ProbationWindow)
                : new Probation(fresh, old, old?.Conn.Dll ?? _targetDll, _servedStamp, stamp, UtcNow + _opt.ProbationWindow);
        _probation = probation;
        fresh.Ready = true;
        _active = fresh;
        if (old is not null)
        {
            old.Draining = true;
            old.DrainGen++;
        }
        Signal();
        RecordServing(fresh, report);
        RecordDraining();
        _state.SwapsOk++;
        // A respawn that answers may still die young again: the streak ends only when a child
        // outlives CrashLoopWindow (OnChildGoneAsync) or a registered swap lands.
        if (kind != SpawnKind.Respawn) _state.ConsecutiveFailures = 0;
        _state.LastSwap = new SwapRecord(UtcNow, reason, old?.Build, toBuild, "ok", null);
        _state.FallbackDll = probation?.OldDll;
        if (initResult is not null) _state.CapabilitiesChanged = InitDrift(initResult);
        _targetDll = dll;
        _targetProven = true;
        _state.ProvenMissing = null;
        if (stamp is not null) _servedStamp = stamp;
        _nextRespawn = DateTime.MinValue;
        // A RESPAWN of the way back leaves a refused registration pending: it is retried on its own
        // backoff behind the child that now serves (TickAsync). Anything else that lands clears it.
        if (kind == SpawnKind.Respawn) return;
        _failedStamp = null;
        _nextRetry = DateTime.MinValue;
    }

    /// <summary>Replays the session's initialize to a new child: it must answer, on the session's protocol.</summary>
    private async Task<JsonObject> InitializeFreshAsync(Child fresh, JsonNode initParams, string? protocol, CancellationToken ct)
    {
        var resp = await AskAsync(fresh, "gwf-init-", "initialize", initParams, ct).ConfigureAwait(false);
        if (resp["error"] is JsonNode err) throw new SwapRefusedException("new child refused initialize: " + (string?)err["message"]);
        if (resp["result"] is not JsonObject result) throw new SwapRefusedException("new child answered initialize with no result");
        var got = (string?)result["protocolVersion"];
        if (protocol is not null && got != protocol)
            throw new SwapRefusedException("new child negotiated protocol " + got + ", the session is on " + protocol);
        return result;
    }

    /// <summary>
    /// Once the session itself is initialized: notifications/initialized, then a NON-EMPTY
    /// tools/list. Answering the handshake proves the process starts, not that it serves (review
    /// 2026-11-14: a build that answered initialize and died took the tools away).
    /// </summary>
    private async Task ProbeFreshAsync(Child fresh, CancellationToken ct)
    {
        await WriteToNewChildAsync(fresh, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", "notifications/initialized", ct).ConfigureAwait(false);
        var list = await AskAsync(fresh, "gwf-probe-", "tools/list", new JsonObject(), ct).ConfigureAwait(false);
        if (list["error"] is JsonNode lerr) throw new SwapRefusedException("new child refused tools/list: " + (string?)lerr["message"]);
        if (list["result"]?["tools"] is not JsonArray { Count: > 0 })
            throw new SwapRefusedException("new child listed no tools");
    }

    private async Task<JsonObject> AskAsync(Child c, string prefix, string method, JsonNode prms, CancellationToken ct)
    {
        var id = prefix + c.Gen;
        var key = Key(JsonValue.Create(id));
        var waiter = new TaskCompletionSource<JsonObject>(TaskCreationOptions.RunContinuationsAsynchronously);
        lock (_lock)
        {
            if (c.Gone.Task.IsCompleted) throw new SwapRefusedException("new child exited before " + method);
            c.Waiters[key] = waiter;
        }
        var req = new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id, ["method"] = method, ["params"] = prms.DeepClone() };
        await WriteToNewChildAsync(c, Json(req), method, ct).ConfigureAwait(false);
        var done = await Task.WhenAny(waiter.Task, Delay(_opt.InitTimeout, ct)).ConfigureAwait(false);
        if (done != waiter.Task)
        {
            ct.ThrowIfCancellationRequested();
            lock (_lock) c.Waiters.Remove(key);
            throw new TimeoutException("new child did not answer " + method + " within " + _opt.InitTimeout.TotalSeconds + "s");
        }
        try { return await waiter.Task.ConfigureAwait(false); }
        catch (IOException ex) { throw new SwapRefusedException(ex.Message); }
    }

    private async Task WriteToNewChildAsync(Child c, string line, string what, CancellationToken ct)
    {
        try { await WriteChildAsync(c, line, ct).ConfigureAwait(false); }
        catch (ChildHungException ex)
        {
            KillHung(c);
            throw new SwapRefusedException(ex.Message + " during " + what);
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException or InvalidOperationException)
        {
            throw new SwapRefusedException("new child exited before " + what);
        }
    }

    private async Task EndProbationAsync(Probation p)
    {
        var left = p.Until - UtcNow;
        if (left > TimeSpan.Zero) await Task.WhenAny(p.Fresh.Gone.Task, Delay(left)).ConfigureAwait(false);
        bool ended;
        lock (_lock)
        {
            ended = _probation == p && !p.Fresh.Gone.Task.IsCompleted;
            if (ended)
            {
                _probation = null;
                _state.FallbackDll = null;
            }
        }
        if (ended) Persist();
    }

    private async Task RetireFailedAsync(Child c)
    {
        // This child never served the client, so nothing of the session's is lost by stopping it.
        c.Conn.CloseInput();
        await Task.WhenAny(c.Conn.Exited, Delay(_opt.ExitGrace)).ConfigureAwait(false);
        c.Conn.Kill();
        await Task.WhenAny(c.Gone.Task, Delay(_opt.ExitGrace)).ConfigureAwait(false);
    }

    /// <summary>
    /// Closes a replaced child once it owes nothing AND its probation is over (until then it is the
    /// way back). Stops without closing if a probation fall-back revived it (DrainGen moved).
    /// </summary>
    private async Task DrainAsync(Child old, int gen, DateTime keepUntil)
    {
        var deadline = UtcNow + _opt.DrainTimeout;
        while (!old.Gone.Task.IsCompleted)
        {
            int n;
            lock (_lock)
            {
                if (!old.Draining || old.DrainGen != gen) return;
                n = old.Pending.Count;
            }
            var now = UtcNow;
            if (now >= keepUntil && (n == 0 || now >= deadline)) break;
            await Task.WhenAny(old.Gone.Task, Delay(TimeSpan.FromMilliseconds(200))).ConfigureAwait(false);
        }
        List<string> abandoned;
        lock (_lock)
        {
            if (!old.Draining || old.DrainGen != gen) return;
            old.Closing = true;
            abandoned = [.. old.Pending];
            old.Pending.Clear();
            foreach (var k in abandoned) if (_owner.TryGetValue(k, out var o) && o == old) _owner.Remove(k);
            _state.AbandonedRequests += abandoned.Count;
        }
        foreach (var k in abandoned)
        {
            await RespondErrorAsync(JsonNode.Parse(k), _opt.ProductName + " swapped builds and the old one did not answer within " +
                _opt.DrainTimeout.TotalMinutes + " min. The call may not have completed - check, then retry it.", CancellationToken.None)
                .ConfigureAwait(false);
        }
        old.Conn.CloseInput();
        await Task.WhenAny(old.Conn.Exited, Delay(_opt.ExitGrace)).ConfigureAwait(false);
        if (!old.Conn.Exited.IsCompleted) old.Conn.Kill();
        await Task.WhenAny(old.Gone.Task, Delay(_opt.ExitGrace)).ConfigureAwait(false);
        lock (_lock) RecordDraining();
        Persist();
    }

    private async Task ShutdownChildrenAsync()
    {
        List<Child> all;
        lock (_lock) all = [.. _live];
        foreach (var c in all)
        {
            // A child with a write still stuck in its stdin stopped reading: it would never see
            // the EOF it is about to get, and closing an input with a write blocked in it does not
            // close the pipe. Its grace would only be waited out (10s on every session close,
            // review 2026-11-14). It owes this session nothing it can still deliver: killed now.
            // InputBroken too: the close cancelled that write a moment ago (Child.InputBroken).
            if (Volatile.Read(ref c.WritesInFlight) > 0 || c.InputBroken)
            {
                _log("child pid " + c.Conn.Pid + " is not reading its input at session close; killed, not waited on");
                c.Conn.Kill();
            }
            else c.Conn.CloseInput();
        }
        // Gone (the read loop saw EOF and OnChildGone ran) counts as exited: that path may already
        // have disposed the Process, after which Exited is never raised by the runtime.
        static Task Done(Child c) => Task.WhenAny(c.Conn.Exited, c.Gone.Task);
        await Task.WhenAny(Task.WhenAll(all.Select(Done)), Delay(_opt.ExitGrace)).ConfigureAwait(false);
        foreach (var c in all)
        {
            if (!c.Conn.Exited.IsCompleted && !c.Gone.Task.IsCompleted) c.Conn.Kill();
        }
        await Task.WhenAny(Task.WhenAll(all.Select(c => c.Gone.Task)), Delay(_opt.ExitGrace)).ConfigureAwait(false);
        foreach (var c in all)
        {
            try { await c.Conn.DisposeAsync().ConfigureAwait(false); } catch (Exception) { }
        }
    }
}
