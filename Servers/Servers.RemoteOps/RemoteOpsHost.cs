using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;

namespace Mcp.Servers.RemoteOps;

/// <summary>
/// One configured remote-ops server: the consumer's <see cref="RemoteOpsOptions"/> plus the state
/// that must be read exactly ONCE per process -- the mutate gate (an armed gate cannot appear
/// mid-session) and the credential source (its token-file cache). It builds the MCP tools with the
/// consumer's names and text, so a composition root registers them like any other tool:
/// <c>services.AddSingleton(sp =&gt; host.CreateTool(method, sp))</c>.
/// </summary>
public sealed class RemoteOpsHost
{
    public RemoteOpsOptions Options { get; }

    /// <summary>Whether <see cref="RemoteOpsOptions.MutateGateEnv"/> armed the gate when this host was built.</summary>
    public bool MutateArmed { get; }

    internal OpsCredentialSource Credentials { get; }

    public RemoteOpsHost(RemoteOpsOptions options, Func<string, string?>? env = null)
    {
        options.Validate();
        Options = options;
        env ??= Environment.GetEnvironmentVariable;
        MutateArmed = MutateGate.IsOpen(env(options.MutateGateEnv));
        Credentials = OpsCredentialSource.From(options.Endpoint, env);
    }

    /// <summary>The <c>[McpServerTool]</c> methods, in a stable order.</summary>
    public static IReadOnlyList<MethodInfo> ToolMethods { get; } =
        typeof(RemoteOpsTools).GetMethods(BindingFlags.Public | BindingFlags.Instance)
            .Where(m => m.GetCustomAttribute<McpServerToolAttribute>() is not null)
            .OrderBy(m => m.Name, StringComparer.Ordinal)
            .ToArray();

    internal static IReadOnlySet<string> ToolMethodNames { get; } =
        ToolMethods.Select(m => m.Name).ToHashSet(StringComparer.Ordinal);

    /// <summary>The tool's schema-visible parameter names (the cancellation token is not one).</summary>
    internal static IReadOnlySet<string> ParameterNames(string method) =>
        ToolMethods.Single(m => m.Name == method).GetParameters()
            .Where(p => p.ParameterType != typeof(CancellationToken))
            .Select(p => p.Name!)
            .ToHashSet(StringComparer.Ordinal);

    /// <summary>The served name: <c>{prefix}_{the SDK's own name for the method}</c> -- the SDK's
    /// naming rule is asked, never copied.</summary>
    public string ServedName(string method) => $"{Options.ToolPrefix}_{SdkName(method)}";

    private static readonly Dictionary<string, string> _sdkNames = ToolMethods.ToDictionary(
        m => m.Name,
        m => McpServerTool.Create(m, _ => throw new InvalidOperationException("naming only")).ProtocolTool.Name,
        StringComparer.Ordinal);

    internal static string SdkName(string method) => _sdkNames[method];

    /// <summary>
    /// One MCP tool for <paramref name="method"/>: the consumer's served name and description, its
    /// parameter descriptions patched into the input schema, a fresh <see cref="RemoteOpsTools"/>
    /// per call (as the SDK's own type registration does). <paramref name="services"/> may be null
    /// for naming/inspection.
    /// </summary>
    public McpServerTool CreateTool(MethodInfo method, IServiceProvider? services = null)
    {
        if (!ToolMethodNames.Contains(method.Name) || method.DeclaringType != typeof(RemoteOpsTools))
            throw new ArgumentException($"{method.Name} is not a remote-ops tool", nameof(method));
        Options.Tools.TryGetValue(method.Name, out var text);
        var tool = McpServerTool.Create(method, _ => new RemoteOpsTools(this), new McpServerToolCreateOptions
        {
            Name = ServedName(method.Name),
            Description = text?.Description,
            Services = services,
        });
        if (text?.Params is { Count: > 0 } pars)
            tool.ProtocolTool.InputSchema = PatchParams(tool.ProtocolTool.InputSchema, pars);
        return tool;
    }

    /// <summary>Every tool, built for <paramref name="services"/>.</summary>
    public IReadOnlyList<McpServerTool> CreateTools(IServiceProvider? services = null) =>
        ToolMethods.Select(m => CreateTool(m, services)).ToArray();

    internal static JsonElement PatchParams(JsonElement schema, IReadOnlyDictionary<string, string> pars)
    {
        var node = JsonNode.Parse(schema.GetRawText())!.AsObject();
        var props = node["properties"]?.AsObject()
                    ?? throw new InvalidOperationException("tool schema has no properties to describe");
        foreach (var (name, description) in pars)
        {
            var prop = props[name]?.AsObject()
                       ?? throw new InvalidOperationException($"tool schema has no parameter '{name}'");
            prop["description"] = description;
        }
        return JsonSerializer.SerializeToElement(node);
    }

    /// <summary>The served names of the read-only tools, for refusal text.</summary>
    internal IEnumerable<string> ReadOnlyServedNames => MutateGate.ReadOnlyTools.Select(ServedName);
}
