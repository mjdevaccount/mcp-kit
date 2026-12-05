using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Mcp.Gateway.Front;

/// <summary>The last swap attempt, as the census reads it.</summary>
public sealed record SwapRecord(
    [property: JsonPropertyName("at")] DateTime At,
    [property: JsonPropertyName("reason")] string Reason,
    [property: JsonPropertyName("from_build")] string? FromBuild,
    [property: JsonPropertyName("to_build")] string? ToBuild,
    [property: JsonPropertyName("result")] string Result,
    [property: JsonPropertyName("error")] string? Error);

/// <summary>
/// The front's own account of itself, one JSON file per front:
/// <c>%USERPROFILE%\.claude\gateway-fronts\&lt;front pid&gt;.json</c>.
///
/// WHAT FAILS SILENTLY HERE, AND WHERE IT LANDS. A swap that fails leaves the session on the old
/// build (or, after a child crash, with NO child) and nothing in the session says so. This file is
/// where the front says it: build served, last swap and its error, consecutive failures. It holds
/// env NAMES only, never a value. The outside watcher is stale-process-scan.ps1's gateway census,
/// which reads it beside the process table -- the process table is the truth about which build a
/// child runs; this file supplies the reason.
/// </summary>
public sealed class FrontState
{
    [JsonPropertyName("front_pid")] public int FrontPid { get; set; }
    [JsonPropertyName("front_started")] public DateTime FrontStarted { get; set; }
    [JsonPropertyName("front_version")] public int FrontVersion { get; set; } = FrontInfo.Version;
    [JsonPropertyName("front_dll")] public string? FrontDll { get; set; }
    [JsonPropertyName("pointer")] public string? Pointer { get; set; }
    [JsonPropertyName("child_pid")] public int? ChildPid { get; set; }
    [JsonPropertyName("child_dll")] public string? ChildDll { get; set; }
    [JsonPropertyName("child_build")] public string? ChildBuild { get; set; }
    [JsonPropertyName("draining")] public int Draining { get; set; }

    /// <summary>DLLs of retired children still draining; register.ps1 must not prune their dirs.</summary>
    [JsonPropertyName("draining_dlls")] public IReadOnlyList<string> DrainingDlls { get; set; } = [];
    [JsonPropertyName("swaps_ok")] public int SwapsOk { get; set; }
    [JsonPropertyName("swaps_failed")] public int SwapsFailed { get; set; }
    [JsonPropertyName("consecutive_failures")] public int ConsecutiveFailures { get; set; }
    [JsonPropertyName("abandoned_requests")] public int AbandonedRequests { get; set; }
    [JsonPropertyName("last_swap")] public SwapRecord? LastSwap { get; set; }
    [JsonPropertyName("env_reloaded")] public IReadOnlyList<string> EnvReloaded { get; set; } = [];
    [JsonPropertyName("env_kept")] public IReadOnlyList<string> EnvKept { get; set; } = [];
    [JsonPropertyName("env_unset")] public IReadOnlyList<string> EnvUnset { get; set; } = [];
    [JsonPropertyName("env_pinned")] public IReadOnlyList<string> EnvPinned { get; set; } = [];

    /// <summary>The DLL a probation fall-back would return to; register.ps1 must not prune its dir.</summary>
    [JsonPropertyName("fallback_dll")] public string? FallbackDll { get; set; }

    /// <summary>A build that died on probation: not retried until current.txt changes again.</summary>
    [JsonPropertyName("bad_build")] public string? BadBuild { get; set; }

    /// <summary>
    /// The last PROVEN build (the way back when no child serves) whose DLL is gone from disk: the
    /// front cannot converge to it and says so here (the census pages it) instead of looping.
    /// Cleared once any child serves again.
    /// </summary>
    [JsonPropertyName("proven_missing")] public string? ProvenMissing { get; set; }

    /// <summary>
    /// The session's initialize was in flight to a child that died before answering it: the client
    /// got an error and will never complete the handshake, so the front spawns nothing for it (the
    /// census pages it). Cleared when the client sends a new initialize.
    /// </summary>
    [JsonPropertyName("session_init_failed")] public string? SessionInitFailed { get; set; }

    /// <summary>
    /// What a swapped-in build answered differently from what the session negotiated (capabilities,
    /// instructions, serverInfo.name). A session cannot renegotiate mid-flight, so this is a FACT
    /// for the census (informational; it clears when the session restarts), not something fixed.
    /// </summary>
    [JsonPropertyName("capabilities_changed")] public IReadOnlyList<string>? CapabilitiesChanged { get; set; }

    /// <summary>The swap watcher's heartbeat. A stale tick on a live front = no swap can happen.</summary>
    [JsonPropertyName("watcher_tick")] public DateTime? WatcherTick { get; set; }

    [JsonPropertyName("watcher_errors")] public int WatcherErrors { get; set; }
    [JsonPropertyName("watcher_last_error")] public string? WatcherLastError { get; set; }

    /// <summary>
    /// Watcher reads of current.txt that returned an ERROR, not a stamp (missing, unreadable, being
    /// written, naming a missing DLL), since the front started. A front that cannot read its pointer
    /// never sees a registration, and a re-registration of the SAME build (a credential rotation)
    /// moves no DLL, so the census's process table cannot see that it was missed either.
    /// </summary>
    [JsonPropertyName("pointer_read_errors")] public int PointerReadErrors { get; set; }

    /// <summary>When the CURRENT run of failed reads began; null once a read returns a stamp. The census pages an old one.</summary>
    [JsonPropertyName("pointer_unreadable_since")] public DateTime? PointerUnreadableSince { get; set; }

    /// <summary>The last read error's own words (kept after a recovery, as history).</summary>
    [JsonPropertyName("pointer_last_error")] public string? PointerLastError { get; set; }
    [JsonPropertyName("written_at")] public DateTime WrittenAt { get; set; }

    /// <summary>
    /// A copy to write OUTSIDE the relay's lock. Shallow is enough: every list and record here is
    /// replaced whole, never mutated in place.
    /// </summary>
    public FrontState Snapshot() => (FrontState)MemberwiseClone();
}

public interface IFrontStateSink
{
    void Write(FrontState state);
    void Remove();
}

public sealed class FrontStateFile : IFrontStateSink
{
    public const string DirEnv = "MCP_GATEWAY_FRONT_STATE_DIR";
    private static readonly JsonSerializerOptions Json = new() { WriteIndented = true };
    private readonly string _path;
    private readonly Action<string> _log;
    private readonly object _lock = new();

    public FrontStateFile(string dir, int pid, Action<string> log)
    {
        Directory.CreateDirectory(dir);
        _path = Path.Combine(dir, pid + ".json");
        _log = log;
    }

    public static string DefaultDir(Func<string, string?> env) =>
        env(DirEnv) is { Length: > 0 } d
            ? d
            : Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "gateway-fronts");

    public void Write(FrontState state)
    {
        lock (_lock)
        {
            try
            {
                state.WrittenAt = DateTime.UtcNow;
                var tmp = _path + ".tmp";
                File.WriteAllText(tmp, JsonSerializer.Serialize(state, Json));
                File.Move(tmp, _path, overwrite: true);
            }
            catch (Exception ex)
            {
                // NEVER fatal to the session: telemetry housekeeping must not take the tools away.
                // The census reports a front-capable gateway with no state file as front_unreported,
                // so this failure is still seen from outside.
                _log("state file not written: " + ex.GetType().Name + ": " + ex.Message);
            }
        }
    }

    public void Remove()
    {
        lock (_lock)
        {
            try { File.Delete(_path); } catch (Exception) { /* a leftover is pruned by the next front */ }
        }
    }

    /// <summary>
    /// Deletes files left by fronts that are gone (hard-killed fronts never reach Remove). A file is
    /// kept ONLY when its pid is alive, readable by us, and started when the file says the front
    /// started. Anything else -- no such pid, a reused pid, a pid we may not open (csrss, a SYSTEM
    /// service: Process.StartTime throws Access denied), a corrupt file -- is not a live front of
    /// ours, so the file goes. Never throws: a front that died here would leave every new session
    /// without its tools, and the census would see nothing because no front ran (review 2026-11-14).
    /// </summary>
    public static int PruneDead(string dir, Action<string>? log = null) => PruneDead(dir, log, StartTimeOf);

    /// <summary>The OS lookup PruneDead uses; tests pass their own to reach the Access-denied path on
    /// any host (an elevated CI runner CAN read csrss, so a real protected pid is not portable).</summary>
    internal static int PruneDead(string dir, Action<string>? log, Func<int, DateTime> startTimeOf)
    {
        var n = 0;
        IEnumerable<string> files;
        try
        {
            if (!Directory.Exists(dir)) return 0;
            files = Directory.EnumerateFiles(dir, "*.json").ToList();
        }
        catch (Exception ex)
        {
            log?.Invoke("prune skipped: " + ex.GetType().Name);
            return 0;
        }
        foreach (var f in files)
        {
            try
            {
                if (!int.TryParse(Path.GetFileNameWithoutExtension(f), out var pid)) continue;
                if (IsLiveFront(f, pid, startTimeOf)) continue;
                File.Delete(f);
                n++;
            }
            catch (Exception ex)
            {
                log?.Invoke("prune: left " + Path.GetFileName(f) + " (" + ex.GetType().Name + ")");
            }
        }
        return n;
    }

    private static DateTime StartTimeOf(int pid)
    {
        using var p = Process.GetProcessById(pid);
        return p.StartTime.ToUniversalTime();
    }

    private static bool IsLiveFront(string file, int pid, Func<int, DateTime> startTimeOf)
    {
        FrontState? state;
        try { state = JsonSerializer.Deserialize<FrontState>(File.ReadAllText(file)); }
        catch (JsonException) { return false; }
        if (state is null) return false;
        try
        {
            return Math.Abs((startTimeOf(pid) - state.FrontStarted).TotalSeconds) < 2;
        }
        catch (Exception)
        {
            // ArgumentException: no such pid. Win32Exception (Access denied) / InvalidOperation
            // (exited between the calls): not a front of ours either way.
            return false;
        }
    }
}
