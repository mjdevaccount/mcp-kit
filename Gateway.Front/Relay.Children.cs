using System.Text.Json.Nodes;

namespace Mcp.Gateway.Front;

/// <summary>Children -> client: responses, child-initiated requests, and what a child's death does.</summary>
public sealed partial class Relay
{
    private async Task ChildReadLoopAsync(Child c)
    {
        try
        {
            string? line;
            while ((line = await c.Conn.ReadLineAsync(CancellationToken.None).ConfigureAwait(false)) is not null)
            {
                if (string.IsNullOrWhiteSpace(line)) continue;
                try { await HandleChildLineAsync(c, line).ConfigureAwait(false); }
                catch (Exception ex) { _log("child pid " + c.Conn.Pid + " line not routed (" + ex.GetType().Name + ")"); }
            }
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException or InvalidOperationException) { }
        try { await OnChildGoneAsync(c).ConfigureAwait(false); }
        catch (Exception ex) { _log("child pid " + c.Conn.Pid + " exit handling failed (" + ex.GetType().Name + ")"); }
    }

    private async Task HandleChildLineAsync(Child c, string line)
    {
        var msg = ParseObject(line);
        if (msg is null)
        {
            // stdout IS the protocol channel: anything that is not a JSON-RPC object would corrupt
            // the client's stream. Dropped, and only its size logged (it could hold anything).
            _log("dropped a " + line.Length + "-char non-JSON line from child pid " + c.Conn.Pid);
            return;
        }
        var method = (string?)msg["method"];
        var hasId = msg.ContainsKey("id");
        if (method is not null && hasId)
        {
            // A request FROM the child: give it an id no other child can also be using.
            var frontId = "gwf-" + Interlocked.Increment(ref _serverReqSeq);
            lock (_lock) _serverReqs[Key(JsonValue.Create(frontId))] = (c, msg["id"]?.DeepClone());
            msg["id"] = frontId;
            await WriteClientAsync(Json(msg)).ConfigureAwait(false);
            return;
        }
        if (method == "notifications/cancelled")
        {
            // The child cancelling ITS OWN request to the client: the client only knows the gwf id.
            var childKey = Key(msg["params"]?["requestId"]);
            string? frontKey;
            lock (_lock)
            {
                frontKey = _serverReqs.FirstOrDefault(kv => kv.Value.Child == c && Key(kv.Value.Id) == childKey).Key;
                if (frontKey is not null) _serverReqs.Remove(frontKey);
            }
            if (frontKey is null || msg["params"] is not JsonObject prms) return;   // nothing the client knows about
            prms["requestId"] = JsonNode.Parse(frontKey);
            await WriteClientAsync(Json(msg)).ConfigureAwait(false);
            return;
        }
        if (method is not null)
        {
            await WriteClientAsync(line).ConfigureAwait(false);
            return;
        }
        if (!hasId) return;
        var key = Key(msg["id"]);
        TaskCompletionSource<JsonObject>? waiter;
        bool forward = false;
        bool isClientInit = false;
        lock (_lock)
        {
            if (!c.Waiters.Remove(key, out waiter))
            {
                // Forward only what this child still owes. A request abandoned at drain timeout was
                // already answered with an error; a late real answer must not be a second response.
                forward = c.Pending.Remove(key);
                if (forward && _owner.TryGetValue(key, out var o) && o == c) _owner.Remove(key);
                isClientInit = forward && key == _initKey;
            }
        }
        if (waiter is not null)
        {
            waiter.TrySetResult(msg);
            return;
        }
        if (!forward)
        {
            _log("dropped a response for id " + key + " from pid " + c.Conn.Pid + " (already answered, cancelled, or never routed there)");
            return;
        }
        if (isClientInit) line = NoteInitializeResult(msg) ?? line;
        await WriteClientAsync(line).ConfigureAwait(false);
    }

    /// <summary>
    /// Records what the session negotiated (a replacement must match the protocol revision; a
    /// capability drift is recorded) and makes sure the session was told tools can change: the swap
    /// announces itself with tools/list_changed, and a client may ignore that from a server that did
    /// not declare it. Returns a rewritten line, or null to forward the original bytes.
    /// </summary>
    private string? NoteInitializeResult(JsonObject msg)
    {
        if (msg["result"] is not JsonObject result) return null;
        lock (_lock)
        {
            _negotiatedProtocol = (string?)result["protocolVersion"];
            _sessionInit = InitFacts(result);
        }
        if (result["capabilities"]?["tools"] is JsonObject tools && (bool?)tools["listChanged"] != true)
        {
            tools["listChanged"] = true;
            return Json(msg);
        }
        return null;
    }

    /// <summary>What a session cannot renegotiate mid-flight, normalised (listChanged is always forced on).</summary>
    private static JsonObject InitFacts(JsonObject result)
    {
        var caps = result["capabilities"]?.DeepClone() as JsonObject ?? [];
        if (caps["tools"] is JsonObject t) t["listChanged"] = true;
        return new JsonObject
        {
            ["capabilities"] = caps,
            ["instructions"] = result["instructions"]?.DeepClone(),
            ["serverInfo.name"] = result["serverInfo"]?["name"]?.DeepClone(),
        };
    }

    /// <summary>Caller holds _lock. Which negotiated facts a new child answers differently; null = none.</summary>
    private IReadOnlyList<string>? InitDrift(JsonObject newResult)
    {
        if (_sessionInit is null) return null;
        var now = InitFacts(newResult);
        var drift = _sessionInit.Select(kv => kv.Key).Where(k => !JsonNode.DeepEquals(_sessionInit[k], now[k])).ToList();
        return drift.Count == 0 ? null : drift;
    }

    private async Task OnChildGoneAsync(Child c)
    {
        List<string> orphaned;
        List<TaskCompletionSource<JsonObject>> waiters;
        bool wasActive;
        Child? revived = null;
        string? note = null;
        lock (_lock)
        {
            orphaned = [.. c.Pending];
            c.Pending.Clear();
            foreach (var k in orphaned) if (_owner.TryGetValue(k, out var o) && o == c) _owner.Remove(k);
            foreach (var k in _serverReqs.Where(kv => kv.Value.Child == c).Select(kv => kv.Key).ToList()) _serverReqs.Remove(k);
            waiters = [.. c.Waiters.Values];
            c.Waiters.Clear();
            _live.Remove(c);
            RecordDraining();
            if (_initKey is not null && _negotiatedProtocol is null && orphaned.Contains(_initKey))
            {
                // The session's initialize dies with this child, unanswered: the error below is the
                // client's answer to it. Forget it -- a later child must never be handshaken with a
                // replay of an initialize the client has already seen fail (TickAsync: initDead).
                _initParams = null;
                _initKey = null;
                _state.SessionInitFailed = "child pid " + c.Conn.Pid + " (" + c.Build + ") exited before answering the session's initialize; " +
                                           "the client got an error and will not finish the handshake -- nothing is spawned until it sends a new initialize";
            }
            wasActive = _active == c;
            if (wasActive && !_shutdown)
            {
                // Decided in the SAME lock that clears _active: nothing can respawn in between.
                _active = null;
                _state.ChildPid = null;
                revived = DecideAfterActiveDied(c, orphaned.Count, out note);
            }
        }
        foreach (var w in waiters) w.TrySetException(new IOException("child exited before answering the front"));
        c.Gone.TrySetResult();
        if (!_shutdown)
        {
            foreach (var k in orphaned)
            {
                await RespondErrorAsync(JsonNode.Parse(k), _opt.ProductName + " child (pid " + c.Conn.Pid +
                    ") exited before answering. The call may not have completed - check, then retry it.", CancellationToken.None)
                    .ConfigureAwait(false);
            }
            if (wasActive)
            {
                _log(note!);
                Persist();
                if (revived is not null)
                {
                    await FlushParkedAsync().ConfigureAwait(false);
                    await WriteClientAsync("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}").ConfigureAwait(false);
                }
                _wake.Release();
            }
        }
        await c.Conn.DisposeAsync().ConfigureAwait(false);
    }

    /// <summary>
    /// Caller holds _lock; the active child <paramref name="c"/> just died. A new build on probation
    /// that died young sends the session BACK (to the still-running old child if there is one, else
    /// to the old DLL via the watcher) and is marked bad. Any other young death backs off; an old
    /// death respawns at once. Returns the revived old child, if any.
    /// </summary>
    private Child? DecideAfterActiveDied(Child c, int orphaned, out string note)
    {
        var now = UtcNow;
        var age = now - c.Started;
        var p = _probation;
        if (p is not null && p.Fresh == c && now < p.Until)
        {
            _probation = null;
            _badStamp = p.NewStamp;
            _servedStamp = p.OldStamp;
            _targetDll = p.OldDll;
            _state.FallbackDll = null;
            _state.BadBuild = c.Build;
            _state.SwapsFailed++;
            _state.ConsecutiveFailures++;
            _targetProven = true;
            _nextRespawn = DateTime.MinValue;
            _state.LastSwap = new SwapRecord(now, "probation", c.Build, GatewayPointer.BuildOf(p.OldDll), "failed",
                "new build exited " + (int)age.TotalSeconds + "s after the switch; back on the previous build, not retried until current.txt changes");
            if (p.Old is { } old && !old.Closing && !old.Gone.Task.IsCompleted)
            {
                old.Draining = false;
                old.DrainGen++;
                _active = old;
                Signal();
                RecordServing(old, null);
                RecordDraining();
                note = "new build " + c.Build + " (pid " + c.Conn.Pid + ") died on probation; serving " + old.Build + " (pid " + old.Conn.Pid + ") again";
                return old;
            }
            note = "new build " + c.Build + " died on probation; respawning the previous build " + GatewayPointer.BuildOf(p.OldDll);
            return null;
        }
        _state.LastSwap = new SwapRecord(now, "child-exited", c.Build, null, "child_exited", orphaned + " request(s) answered with an error");
        if (age < _opt.CrashLoopWindow)
        {
            // A child that dies soon after it started is a crash LOOP in the making: back off as for
            // a failed swap instead of respawning at once, every time, forever.
            _state.ConsecutiveFailures++;
            _nextRespawn = Backoff();
            note = "active child pid " + c.Conn.Pid + " exited after " + (int)age.TotalSeconds + "s; respawning after backoff";
        }
        else
        {
            _state.ConsecutiveFailures = 0;
            _nextRespawn = DateTime.MinValue;
            note = "active child pid " + c.Conn.Pid + " exited; respawning";
        }
        return null;
    }
}
