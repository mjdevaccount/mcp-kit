using System.Text.Json.Nodes;
using System.Threading.Channels;

namespace Mcp.Gateway.Front;

/// <summary>Client -> children: the dispatcher, parking, cancels, and responses to child requests.</summary>
public sealed partial class Relay
{
    private async Task DispatchAsync(ChannelReader<string> inbox, CancellationToken ct)
    {
        try
        {
            await foreach (var line in inbox.ReadAllAsync(ct).ConfigureAwait(false))
            {
                await _routeLock.WaitAsync(ct).ConfigureAwait(false);
                try { await HandleClientLineAsync(line, ct).ConfigureAwait(false); }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
                catch (Exception ex) { _log("dispatch error (" + ex.GetType().Name + "); message dropped, still routing"); }
                finally { _routeLock.Release(); }
            }
        }
        catch (OperationCanceledException) { }
    }

    private async Task HandleClientLineAsync(string line, CancellationToken ct)
    {
        var msg = ParseObject(line);
        if (msg is null)
        {
            // A batch or something unparseable: nothing to route by, so the active child gets it
            // (it answers with its own parse error).
            await ToActiveOrParkAsync(line, null, null, null, null, ct).ConfigureAwait(false);
            return;
        }
        var method = (string?)msg["method"];
        var hasId = msg.ContainsKey("id");
        if (method is not null && hasId)
        {
            await RouteRequestAsync(msg, method, line, ct).ConfigureAwait(false);
        }
        else if (method is not null)
        {
            await RouteNotificationAsync(msg, method, line, ct).ConfigureAwait(false);
        }
        else if (hasId)
        {
            await RouteResponseToChildAsync(msg, ct).ConfigureAwait(false);
        }
    }

    private async Task RouteRequestAsync(JsonObject msg, string method, string line, CancellationToken ct)
    {
        var key = Key(msg["id"]);
        bool delivered;
        lock (_lock) delivered = _active is not null && _parked.Count == 0;
        if (!delivered && method == "ping")
        {
            // Liveness of the SERVER, which is this process: answered here, never parked.
            await WriteClientAsync(Json(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = msg["id"]?.DeepClone(), ["result"] = new JsonObject() }), ct)
                .ConfigureAwait(false);
            return;
        }
        if (method == "initialize")
        {
            // A new handshake: whatever killed the last one, the session wants a child again.
            lock (_lock) _state.SessionInitFailed = null;
        }
        await ToActiveOrParkAsync(line, key, msg["id"], method, msg["params"], ct).ConfigureAwait(false);
    }

    /// <summary>
    /// The one place a client message is either handed to the active child (ownership recorded in
    /// the same lock that read _active) or parked behind earlier parked messages.
    /// </summary>
    private async Task ToActiveOrParkAsync(string line, string? key, JsonNode? id, string? method, JsonNode? prms, CancellationToken ct)
    {
        Child? child;
        lock (_lock)
        {
            child = _parked.Count == 0 ? _active : null;
            if (child is not null)
            {
                NoteDelivered(method, prms, key);
                if (key is not null)
                {
                    child.Pending.Add(key);
                    _owner[key] = child;
                }
            }
            else
            {
                _parked.Add(new Parked(line, key, id?.DeepClone(), method, prms?.DeepClone(), UtcNow + _opt.NoChildWait));
            }
        }
        if (child is not null)
        {
            await TryWriteChildAsync(child, line, key, ct).ConfigureAwait(false);
            return;
        }
        _wake.Release();   // the watcher respawns now rather than at its next poll
    }

    /// <summary>Caller holds _lock. Records what the replay of a later swap needs, once it is SENT.</summary>
    private void NoteDelivered(string? method, JsonNode? prms, string? key)
    {
        if (method == "initialize")
        {
            _initParams = prms?.DeepClone();
            _initKey = key;
        }
        else if (method == "notifications/initialized")
        {
            _initializedSeen = true;
        }
    }

    /// <summary>
    /// Hands everything parked to the active child, in arrival order. Called after every activation
    /// and on every watcher tick. BOUNDED: the routing lock is held by a dispatcher write, which is
    /// itself bounded by ChildWriteTimeout; if the lock still is not free the parked messages stay
    /// parked (in order) for the next tick, and the caller -- a swap, the watcher -- moves on.
    /// </summary>
    private async Task FlushParkedAsync()
    {
        lock (_lock)
        {
            if (_active is null || _parked.Count == 0) return;
        }
        if (!await WaitAsync(_routeLock, _opt.ChildWriteTimeout * 2).ConfigureAwait(false))
        {
            _log("parked messages not flushed this time (routing busy); retried on the next watcher tick");
            return;
        }
        try
        {
            Child? child;
            List<Parked> items;
            lock (_lock)
            {
                child = _active;
                if (child is null || _parked.Count == 0) return;
                items = [.. _parked];
                _parked.Clear();
                foreach (var p in items)
                {
                    NoteDelivered(p.Method, p.Params, p.Key);
                    if (p.Key is null) continue;
                    child.Pending.Add(p.Key);
                    _owner[p.Key] = child;
                }
            }
            foreach (var p in items) await TryWriteChildAsync(child, p.Line, p.Key, CancellationToken.None).ConfigureAwait(false);
        }
        finally { _routeLock.Release(); }
    }

    /// <summary>Parked REQUESTS past their deadline get an error (never silence); notifications wait.</summary>
    private async Task ReapParkedAsync(CancellationToken ct)
    {
        using var timer = new PeriodicTimer(TimeSpan.FromMilliseconds(250), _time);
        try
        {
            while (await timer.WaitForNextTickAsync(ct).ConfigureAwait(false))
            {
                try
                {
                    List<Parked> expired;
                    var now = UtcNow;
                    lock (_lock)
                    {
                        expired = _parked.Where(p => p.Key is not null && p.Deadline <= now).ToList();
                        if (expired.Count > 0) _parked.RemoveAll(p => p.Key is not null && p.Deadline <= now);
                    }
                    foreach (var p in expired)
                    {
                        await RespondErrorAsync(p.Id, "no " + _opt.ProductName + " child came up within " + _opt.NoChildWait.TotalSeconds +
                            "s (front pid " + _state.FrontPid + "; see ~/.claude/gateway-fronts). The call was not run - retry it.", ct)
                            .ConfigureAwait(false);
                    }
                }
                catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
                catch (Exception ex) { _log("reaper error (" + ex.GetType().Name + "); still reaping"); }
            }
        }
        catch (OperationCanceledException) { }
    }

    private async Task RouteNotificationAsync(JsonObject msg, string method, string line, CancellationToken ct)
    {
        if (method == "notifications/cancelled")
        {
            await RouteCancelAsync(msg, line, ct).ConfigureAwait(false);
            return;
        }
        if (method == "notifications/roots/list_changed")
        {
            // Every child that SERVES this session (the active one, draining ones); never one still
            // in its handshake, which must see its initialize first (6a).
            List<Child> all;
            Child? active;
            lock (_lock)
            {
                all = [.. _live.Where(x => x.Ready)];
                active = _active;
            }
            foreach (var t in all)
            {
                if (t == active) await TryWriteChildAsync(t, line, null, ct).ConfigureAwait(false);
                else WriteAside(t, line);
            }
            return;
        }
        await ToActiveOrParkAsync(line, null, null, method, null, ct).ConfigureAwait(false);
    }

    /// <summary>
    /// A client cancel. ModelContextProtocol 2.4.0 (McpSessionHandler.ProcessMessageAsync) sends NO
    /// response when the handler honours the token, and a normal one when it finishes anyway -- so
    /// both happen. The id is released from the child after CancelGrace either way: a late answer
    /// inside the grace is forwarded, one after it is dropped, and a drain never waits on it.
    /// </summary>
    private async Task RouteCancelAsync(JsonObject msg, string line, CancellationToken ct)
    {
        var rk = Key(msg["params"]?["requestId"]);
        Child? target;
        bool wasParked;
        lock (_lock)
        {
            wasParked = _parked.RemoveAll(p => p.Key == rk) > 0;
            target = wasParked ? null : _owner.GetValueOrDefault(rk);
        }
        if (wasParked)
        {
            _log("cancelled id " + rk + " before it reached any child; dropped");
            return;
        }
        if (target is null) return;
        await WriteToOwnerAsync(target, line, ct).ConfigureAwait(false);
        _ = Task.Run(async () =>
        {
            await Delay(_opt.CancelGrace).ConfigureAwait(false);
            bool released;
            lock (_lock)
            {
                released = target.Pending.Remove(rk);
                if (released && _owner.TryGetValue(rk, out var o) && o == target) _owner.Remove(rk);
            }
            if (released) _log("cancelled id " + rk + " released from pid " + target.Conn.Pid + "; a later answer is dropped");
        }, CancellationToken.None);
    }

    private async Task RouteResponseToChildAsync(JsonObject msg, CancellationToken ct)
    {
        (Child Child, JsonNode? Id) target;
        lock (_lock)
        {
            if (!_serverReqs.Remove(Key(msg["id"]), out target)) return;   // child gone: nothing to tell
        }
        msg["id"] = target.Id?.DeepClone();
        await WriteToOwnerAsync(target.Child, Json(msg), ct).ConfigureAwait(false);
    }

    /// <summary>
    /// A cancel or an answer for the child that owns it. To the ACTIVE child it is written in line,
    /// like a request. To any other (draining, revived-then-replaced) child it is written ASIDE:
    /// routing never waits on it, so a draining child that stopped reading cannot hold calls to
    /// the active one for a whole write timeout (review 2026-11-14, third: finding 5).
    /// </summary>
    private async Task WriteToOwnerAsync(Child target, string line, CancellationToken ct)
    {
        bool active;
        lock (_lock) active = _active == target;
        if (active) await TryWriteChildAsync(target, line, null, ct).ConfigureAwait(false);
        else WriteAside(target, line);
    }

    /// <summary>
    /// Fire-and-forget write, still bounded (a hung child is killed by its own timeout) and still in
    /// order: IChildConnection queues the line before WriteChildAsync first yields.
    /// </summary>
    private void WriteAside(Child target, string line) =>
        _ = TryWriteChildAsync(target, line, null, CancellationToken.None).ContinueWith(
            t => { if (t.Exception is { } ex) _log("write to pid " + target.Conn.Pid + " failed (" + ex.InnerException?.GetType().Name + ")"); },
            CancellationToken.None, TaskContinuationOptions.ExecuteSynchronously, TaskScheduler.Default);

    private async Task TryWriteChildAsync(Child child, string line, string? requestKey, CancellationToken ct)
    {
        try
        {
            await WriteChildAsync(child, line, ct).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is IOException or ObjectDisposedException or InvalidOperationException)
        {
            var mine = false;
            if (requestKey is not null)
            {
                lock (_lock)
                {
                    mine = child.Pending.Remove(requestKey);
                    if (_owner.TryGetValue(requestKey, out var o) && o == child) _owner.Remove(requestKey);
                }
            }
            if (ex is ChildHungException) KillHung(child);   // after claiming the request, so the answer below is the one it gets
            if (requestKey is null) return;
            // Only the one that removed it answers it: OnChildGone may be racing us for the same id.
            // CancellationToken.None: an answer owed must not be lost to the shutdown token.
            var why = ex is ChildHungException
                ? ex.Message + " before it took the call. The call did not reach it - retry it."
                : _opt.ProductName + " child (pid " + child.Conn.Pid + ") was gone before the call reached it. The call was not run - retry it.";
            if (mine) await RespondErrorAsync(JsonNode.Parse(requestKey), why, CancellationToken.None).ConfigureAwait(false);
        }
    }
}
