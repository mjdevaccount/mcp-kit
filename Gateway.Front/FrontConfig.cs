namespace Mcp.Gateway.Front;

/// <summary>
/// What the HOST (the composition root that launches the front) knows and this library must not:
/// which environment names a child may be refreshed with, which of them are gates, and the name
/// the front uses for itself in the errors a client sees. Every list defaults to EMPTY, so a front
/// with no config forwards its launch environment unchanged and arms nothing.
/// Environment overrides, read at launch: MCP_GATEWAY_RELOAD_ENV, MCP_GATEWAY_GATE_ENV (comma lists).
/// </summary>
public sealed record FrontConfig
{
    /// <summary>Names refreshed from the Windows User/Machine scope at every spawn (secrets, endpoints, gates).</summary>
    public IReadOnlyList<string> ReloadNames { get; init; } = [];

    /// <summary>Reload names whose value ARMS something: fail closed (see <see cref="ChildEnvironment"/>).</summary>
    public IReadOnlyList<string> GateNames { get; init; } = [];

    /// <summary>The front's name in client-visible errors, e.g. "my-mcp gateway".</summary>
    public string ProductName { get; init; } = RelayOptions.DefaultProductName;
}
