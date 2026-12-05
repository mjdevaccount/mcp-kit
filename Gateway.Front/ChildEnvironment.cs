using System.Collections;

namespace Mcp.Gateway.Front;

/// <summary>What one environment build did, by NAME only. Values never leave this class.</summary>
public sealed record EnvReport(
    IReadOnlyList<string> Reloaded,
    IReadOnlyList<string> Kept,
    IReadOnlyList<string> Unset,
    IReadOnlyList<string> Pinned);

/// <summary>
/// Why a child is being started (backoff, telemetry). It never widens a GATE: every kind gets the
/// same fail-closed rule (see ChildEnvironment).
/// </summary>
public enum SpawnKind
{
    /// <summary>The front's first child.</summary>
    Start,

    /// <summary>A swap to a build register.ps1 named in current.txt (or a retry of one).</summary>
    Registered,

    /// <summary>A replacement for a child that died, or a fall-back: same registration as before.</summary>
    Respawn,
}

/// <summary>
/// The environment every child starts with. THE BASE IS THE FRONT'S OWN LAUNCH ENVIRONMENT -- what
/// the client (Claude Code's `-e`, a project .mcp.json, Claude Desktop's env block) handed it. The
/// Windows User / Machine scope only ever REFRESHES that base, by these rules, per name:
///
/// THE NAMES ARE THE HOST'S: <see cref="FrontConfig.ReloadNames"/> and <see cref="FrontConfig.GateNames"/>,
/// which the composition root passes and MCP_GATEWAY_RELOAD_ENV / MCP_GATEWAY_GATE_ENV override.
/// This class knows no name of its own.
///
/// ORDINARY NAMES (secrets, endpoints: the reload names minus the gates)
///   * absent at launch                       -> stays absent. The scope never ADDS a name the
///                                               client did not pass, unless the name is listed
///                                               in MCP_GATEWAY_RELOAD_ADD.
///   * present at launch and REFRESHABLE      -> the current User value, else Machine value
///                                               (Reloaded); neither -> the launch value (Kept).
///   * present at launch, NOT refreshable     -> the launch value, always (Pinned).
///   A name is refreshable when the registration said its values came from the scope
///   (MCP_GATEWAY_ENV_FROM_SCOPE=1, which a registration script passes with every `-e`), or when its launch
///   value EQUALS the scope value at launch -- so a per-project override that differs from the
///   User scope is never silently replaced by it, while a rotation of a registered secret is
///   picked up without a restart (the reason this class exists: 2026-10-20, a revoked CF Access
///   secret still sent hours later by a session that never re-spawned its server).
///
/// GATES (names whose value ARMS something, e.g. a switch that enables mutating tools) -- FAIL CLOSED:
///   * A gate is armed in a child only if it was armed in the session's LAUNCH env AND is armed in
///     the User/Machine scope right now. Re-read at every spawn, so removing it from the scope
///     disarms the next child, and putting it back re-arms only a session launched armed.
///   * The launch value NEVER moves. No spawn -- a registered swap, its retry, a respawn, a
///     probation fall-back -- can arm a gate in a session that was launched unarmed: that needs a
///     NEW session (review 2026-11-14: a registered swap used to adopt the scope value, so arming
///     the User scope and re-registering armed every open session that never asked).
///     Which is also why the SpawnKind is not consulted for a gate at all.
///   * Armed = 1/true/yes/on, case- and whitespace-insensitive (<see cref="IsArmed"/>; a server
///     reading its own gate should use the same allowlist). Anything else is unset in the child.
/// </summary>
public sealed class ChildEnvironment
{
    /// <summary>No reload name unless the host passes some (<see cref="FrontConfig.ReloadNames"/>).</summary>
    public static readonly IReadOnlyList<string> DefaultReloadNames = [];

    /// <summary>Overrides the reload list (comma-separated names).</summary>
    public const string ReloadListEnv = "MCP_GATEWAY_RELOAD_ENV";

    /// <summary>Overrides the gate list (comma-separated names; each must also be a reload name to reach a child).</summary>
    public const string GateListEnv = "MCP_GATEWAY_GATE_ENV";

    /// <summary>Names the scope may ADD even when the client did not pass them (comma-separated).</summary>
    public const string ReloadAddEnv = "MCP_GATEWAY_RELOAD_ADD";

    /// <summary>Set to 1 by register.ps1: the launch values of the reload names came from the scope.</summary>
    public const string FromScopeEnv = "MCP_GATEWAY_ENV_FROM_SCOPE";

    private static readonly StringComparer Cmp = StringComparer.OrdinalIgnoreCase;

    private readonly Dictionary<string, string> _launch;
    private readonly IReadOnlyList<string> _names;
    private readonly HashSet<string> _addable;
    private readonly HashSet<string> _refreshable;
    private readonly HashSet<string> _gates;
    private readonly Func<string, string?> _user;
    private readonly Func<string, string?> _machine;
    /// <summary>The LAUNCH value of each gate. Read-only after construction (fail closed).</summary>
    private readonly Dictionary<string, string?> _gateBaseline;
    private readonly object _lock = new();

    public ChildEnvironment(IDictionary launch, IReadOnlyList<string> names, IReadOnlyList<string> addable,
        Func<string, string?> userScope, Func<string, string?> machineScope, IReadOnlyList<string>? gates = null)
    {
        _gates = new HashSet<string>(gates ?? [], Cmp);
        _launch = new Dictionary<string, string>(Cmp);
        foreach (DictionaryEntry e in launch)
            if (e.Key is string k && e.Value is string v) _launch[k] = v;
        _names = names;
        _addable = new HashSet<string>(addable, Cmp);
        _user = userScope;
        _machine = machineScope;

        var fromScope = _launch.TryGetValue(FromScopeEnv, out var fs) && fs.Trim() == "1";
        _refreshable = new HashSet<string>(Cmp);
        foreach (var n in names)
        {
            if (IsGate(n) || !_launch.TryGetValue(n, out var lv)) continue;
            if (fromScope || string.Equals(lv, Scope(n), StringComparison.Ordinal)) _refreshable.Add(n);
        }
        _gateBaseline = new Dictionary<string, string?>(Cmp);
        foreach (var g in names.Where(IsGate)) _gateBaseline[g] = _launch.GetValueOrDefault(g);
    }

    public bool IsGate(string name) => _gates.Contains(name);

    /// <summary>The one "armed" allowlist: 1/true/yes/on.</summary>
    public static bool IsArmed(string? value) =>
        (value ?? string.Empty).Trim().ToLowerInvariant() is "1" or "true" or "yes" or "on";

    public static IReadOnlyList<string> NameList(Func<string, string?> env, string var, IReadOnlyList<string> fallback)
    {
        var raw = env(var);
        if (string.IsNullOrWhiteSpace(raw)) return fallback;
        return raw.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
    }

    public (Dictionary<string, string> Env, EnvReport Report) Build(SpawnKind kind)
    {
        _ = kind;   // deliberately unused: no spawn kind may arm a gate (class summary)
        var env = new Dictionary<string, string>(_launch, Cmp);
        var reloaded = new List<string>();
        var kept = new List<string>();
        var unset = new List<string>();
        var pinned = new List<string>();
        lock (_lock)
        {
            foreach (var name in _names)
            {
                var scope = Scope(name);
                if (IsGate(name))
                {
                    var baseline = _gateBaseline.GetValueOrDefault(name);
                    if (IsArmed(baseline) && IsArmed(scope))
                    {
                        env[name] = baseline!;
                        reloaded.Add(name);
                    }
                    else if (env.Remove(name) || IsArmed(baseline))
                    {
                        unset.Add(name);
                    }
                    continue;
                }
                if (!_launch.ContainsKey(name))
                {
                    if (_addable.Contains(name) && scope is not null)
                    {
                        env[name] = scope;
                        reloaded.Add(name);
                    }
                    continue;
                }
                if (!_refreshable.Contains(name))
                {
                    pinned.Add(name);
                }
                else if (scope is not null)
                {
                    env[name] = scope;
                    reloaded.Add(name);
                }
                else
                {
                    kept.Add(name);
                }
            }
        }
        return (env, new EnvReport(reloaded, kept, unset, pinned));
    }

    /// <summary>The real scopes. On a non-Windows host both read null and the launch env is used as is.</summary>
    public static ChildEnvironment FromProcess(FrontConfig? config = null)
    {
        config ??= new FrontConfig();
        Func<string, string?> env = Environment.GetEnvironmentVariable;
        return new ChildEnvironment(Environment.GetEnvironmentVariables(),
            NameList(env, ReloadListEnv, config.ReloadNames),
            NameList(env, ReloadAddEnv, []),
            n => Environment.GetEnvironmentVariable(n, EnvironmentVariableTarget.User),
            n => Environment.GetEnvironmentVariable(n, EnvironmentVariableTarget.Machine),
            NameList(env, GateListEnv, config.GateNames));
    }

    private string? Scope(string name) => NonEmpty(_user(name)) ?? NonEmpty(_machine(name));

    private static string? NonEmpty(string? s) => string.IsNullOrWhiteSpace(s) ? null : s;
}
