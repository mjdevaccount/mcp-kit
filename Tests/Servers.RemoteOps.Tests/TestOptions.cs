using Mcp.Servers.RemoteOps;

namespace Mcp.Servers.RemoteOps.Tests;

/// <summary>A complete consumer config for the tests: every name a placeholder, the fallback
/// window a Mon-Fri 09:15-16:35 New York session (the shape the fence tests pin instants against).</summary>
internal static class TestOptions
{
    public const string Gate = "OPS_TEST_MUTATE";

    public static readonly RemoteOpsOptions Value = new()
    {
        ToolPrefix = "ops",
        HostLabel = "the test host",
        MutateGateEnv = Gate,
        Endpoint = new EndpointOptions { DefaultBaseUrl = "https://ops.example.invalid" },
        Fence = new FenceOptions
        {
            DeployTier = "service",
            UiTier = "ui",
            AdhocTier = "adhoc",
            TimeZone = "America/New_York",
            Days = [DayOfWeek.Monday, DayOfWeek.Tuesday, DayOfWeek.Wednesday, DayOfWeek.Thursday, DayOfWeek.Friday],
            Open = "09:15",
            Close = "16:35",
        },
        Legacy = new LegacyOptions { JobsDir = "/srv/ops/jobs", DiagnoseCommand = "bash ~/ops/diagnose.sh" },
    };

    public static readonly SessionFence Fence = new(Value.Fence);

    public static RemoteOpsTools Tools(bool mutateAllowed, Func<DateTimeOffset>? clock = null,
                                       Func<string, CancellationToken, Task<string>>? askFence = null)
        => new(Value, mutateAllowed, clock, askFence);

    /// <summary>A served name under the test prefix.</summary>
    public static string Served(string method) => new RemoteOpsHost(Value, _ => null).ServedName(method);
}
