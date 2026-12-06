using System.Text.Json;
using System.Text.Json.Serialization;

namespace Mcp.Servers.RemoteOps;

/// <summary>
/// Everything consumer-specific about a remote-ops server, referenced by NAME: the served tool
/// prefix, the control plane's base URL and the env-var names its credentials come from, the
/// mutate gate's env-var name, the market-hours fence's tiers and fallback window, and the text a
/// client sees. The library ships NO value for any of these: a consumer passes them in (C# or
/// <see cref="FromJson"/>), and <see cref="Validate"/> refuses a set that cannot work, at start.
/// </summary>
public sealed class RemoteOpsOptions
{
    /// <summary>Served tool names are <c>{ToolPrefix}_{tool}</c> (e.g. <c>ops_health</c>).</summary>
    public string ToolPrefix { get; init; } = "";

    /// <summary>How refusal text names the managed host (e.g. "the production host").</summary>
    public string HostLabel { get; init; } = "the managed host";

    /// <summary>Env var that arms the mutating tools; read ONCE, when the host is built. Unset = closed.</summary>
    public string MutateGateEnv { get; init; } = "";

    public EndpointOptions Endpoint { get; init; } = new();

    public FenceOptions Fence { get; init; } = new();

    public LegacyOptions Legacy { get; init; } = new();

    /// <summary>What a credential failure tells the operator to do (appended to the 401/403 text).</summary>
    public string CredentialRemedy { get; init; } = "Re-place the credentials, then restart the client.";

    /// <summary>Per-tool text overrides keyed by the C# method name (<c>Health</c>, <c>Exec</c>...).
    /// A tool or parameter without an override keeps the library's own description.</summary>
    public IReadOnlyDictionary<string, ToolText> Tools { get; init; } = new Dictionary<string, ToolText>();

    private static readonly JsonSerializerOptions Json = new()
    {
        PropertyNameCaseInsensitive = true,
        ReadCommentHandling = JsonCommentHandling.Skip,
        AllowTrailingCommas = true,
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow,
        Converters = { new JsonStringEnumConverter() },
    };

    /// <summary>Parse a consumer's JSON config. An unknown key THROWS (a misspelt name is a value
    /// silently not applied), and the result is <see cref="Validate"/>d.</summary>
    public static RemoteOpsOptions FromJson(string json)
    {
        var o = JsonSerializer.Deserialize<RemoteOpsOptions>(json, Json)
                ?? throw new InvalidOperationException("remote-ops config: empty document");
        o.Validate();
        return o;
    }

    /// <summary>Throws naming EVERY problem at once; a set that passes can serve.</summary>
    public void Validate()
    {
        var p = new List<string>();
        if (!System.Text.RegularExpressions.Regex.IsMatch(ToolPrefix, "^[a-z][a-z0-9]*$"))
            p.Add($"ToolPrefix '{ToolPrefix}' must be lower-case letters/digits, starting with a letter");
        if (string.IsNullOrWhiteSpace(MutateGateEnv)) p.Add("MutateGateEnv is required (the gate has no default name)");
        if (!Uri.TryCreate(Endpoint.DefaultBaseUrl, UriKind.Absolute, out var u) || u.Scheme != Uri.UriSchemeHttps)
            p.Add($"Endpoint.DefaultBaseUrl '{Endpoint.DefaultBaseUrl}' must be an absolute https URL");
        foreach (var (k, v) in new[]
                 {
                     ("Endpoint.BaseUrlEnv", Endpoint.BaseUrlEnv), ("Endpoint.CfIdEnv", Endpoint.CfIdEnv),
                     ("Endpoint.CfSecretEnv", Endpoint.CfSecretEnv), ("Endpoint.ApiKeyEnv", Endpoint.ApiKeyEnv),
                     ("Fence.Path", Fence.Path), ("Fence.DeployTier", Fence.DeployTier), ("Fence.UiTier", Fence.UiTier),
                     ("Fence.AdhocTier", Fence.AdhocTier), ("Fence.TimeZone", Fence.TimeZone),
                 })
            if (string.IsNullOrWhiteSpace(v)) p.Add($"{k} is required");
        if (Fence.Days.Count == 0) p.Add("Fence.Days must name at least one day");
        if (!TimeOnly.TryParse(Fence.Open, out var open) || !TimeOnly.TryParse(Fence.Close, out var close) || open >= close)
            p.Add($"Fence.Open/Close '{Fence.Open}'-'{Fence.Close}' must be HH:mm with Open before Close");
        if (!string.IsNullOrWhiteSpace(Fence.TimeZone))
        {
            try { TimeZoneInfo.FindSystemTimeZoneById(Fence.TimeZone); }
            catch (Exception e) when (e is TimeZoneNotFoundException or InvalidTimeZoneException)
            { p.Add($"Fence.TimeZone '{Fence.TimeZone}' is not a known time zone"); }
        }
        var methods = RemoteOpsHost.ToolMethodNames;
        foreach (var name in Tools.Keys.Where(k => !methods.Contains(k)))
            p.Add($"Tools.{name}: no such tool (known: {string.Join(", ", methods)})");
        foreach (var (name, text) in Tools.Where(t => methods.Contains(t.Key)))
        {
            var pars = RemoteOpsHost.ParameterNames(name);
            foreach (var par in (text.Params ?? new Dictionary<string, string>()).Keys.Where(k => !pars.Contains(k)))
                p.Add($"Tools.{name}.Params.{par}: no such parameter (known: {string.Join(", ", pars)})");
        }
        if (p.Count > 0)
            throw new InvalidOperationException("remote-ops config is invalid:\n  " + string.Join("\n  ", p));
    }
}

/// <summary>The control plane and where its credentials come from, by env-var NAME.</summary>
public sealed class EndpointOptions
{
    /// <summary>Base URL when <see cref="BaseUrlEnv"/> resolves to nothing.</summary>
    public string DefaultBaseUrl { get; init; } = "";
    public string BaseUrlEnv { get; init; } = "OPS_API_BASE";
    /// <summary>Optional <c>KEY=value</c> file read per request (keys = the env names below); env is the fallback.</summary>
    public string? TokenFile { get; init; }
    /// <summary>Optional env var overriding <see cref="TokenFile"/>'s path.</summary>
    public string? TokenFileEnv { get; init; }
    public string CfIdEnv { get; init; } = "CF_ACCESS_CLIENT_ID";
    public string CfSecretEnv { get; init; } = "CF_ACCESS_CLIENT_SECRET";
    public string ApiKeyEnv { get; init; } = "OPS_API_KEY";
}

/// <summary>
/// The market-hours fence policy, by NAME: the control plane's fence route and the tier each verb
/// asks for, plus the STATIC window that decides only when the control plane cannot answer.
/// </summary>
public sealed class FenceOptions
{
    public string Path { get; init; } = "/ops/fence";
    public string DeployTier { get; init; } = "";
    public string UiTier { get; init; } = "";
    public string AdhocTier { get; init; } = "";
    /// <summary>IANA (or Windows) time-zone id the fallback window is read in.</summary>
    public string TimeZone { get; init; } = "";
    public IReadOnlyList<DayOfWeek> Days { get; init; } = [];
    /// <summary>Fallback window start (inclusive), HH:mm local to <see cref="TimeZone"/>.</summary>
    public string Open { get; init; } = "";
    /// <summary>Fallback window end (exclusive), HH:mm.</summary>
    public string Close { get; init; } = "";
}

/// <summary>
/// The /ops/exec reads a client falls back to when a control plane predates a dedicated read
/// route. Null = no fallback: the route's own answer is returned as-is.
/// </summary>
public sealed class LegacyOptions
{
    /// <summary>Directory of the control plane's job dirs (status, meta.json, log), read over /ops/exec.</summary>
    public string? JobsDir { get; init; }
    /// <summary>The shell command that prints the diagnose snapshot over /ops/exec.</summary>
    public string? DiagnoseCommand { get; init; }
}

/// <summary>A consumer's text for one tool: its description and per-parameter descriptions.</summary>
public sealed record ToolText(string? Description = null, IReadOnlyDictionary<string, string>? Params = null);
