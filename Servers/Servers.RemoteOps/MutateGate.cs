namespace Mcp.Servers.RemoteOps;

/// <summary>
/// The opt-in gate in front of every remote-ops tool that CHANGES the managed host.
///
/// <para>Why: an MCP session that can also read attacker-influenceable text (web search, page
/// reads, the host's own logs) must not turn that text into state changes on a production host
/// unattended. The policy is <b>the LLM reads and proposes; deterministic code and humans act</b>,
/// so the mutating half is disarmed unless a human armed it out-of-band.</para>
///
/// <para>Arming is deliberately outside the model's reach: the consumer-named env var
/// (<see cref="RemoteOpsOptions.MutateGateEnv"/>) is read from the server PROCESS environment
/// exactly once, when the <see cref="RemoteOpsHost"/> is built. A tool call cannot set it, and
/// neither can a shell command in the same session -- a child process cannot alter an
/// already-running process's environment block.</para>
///
/// <para>Read-only tools are never gated: they are exactly the tools an incident needs, and
/// refusing them would push the operator toward arming everything just to look at a log.</para>
/// </summary>
public static class MutateGate
{
    /// <summary>
    /// Tools that only READ (C# method names). Never gated, never fenced. Kept as data so a test
    /// fails the build when a new tool is added and not classified.
    /// </summary>
    public static readonly string[] ReadOnlyTools =
    {
        nameof(RemoteOpsTools.Health),
        nameof(RemoteOpsTools.Diagnose),
        nameof(RemoteOpsTools.Monitor),
        nameof(RemoteOpsTools.Logs),
        nameof(RemoteOpsTools.Deploys),
        nameof(RemoteOpsTools.DeployStatus),
        // Read-only BY CONSTRUCTION on the server side: the route takes no parameters and runs a
        // fixed argv. The answer to "the fence blocks a read I need" is another read ROUTE, never
        // a carve-out inside exec: `cat x` and `cat x > y` are indistinguishable to any
        // classifier simple enough to trust.
        nameof(RemoteOpsTools.NetEvidence),
        nameof(RemoteOpsTools.FleetUpdates),
    };

    /// <summary>Tools that CHANGE the host. All require the gate; most also take the fence.</summary>
    public static readonly string[] MutatingTools =
    {
        nameof(RemoteOpsTools.Deploy),
        nameof(RemoteOpsTools.UiDeploy),
        nameof(RemoteOpsTools.Rollback),
        nameof(RemoteOpsTools.Service),
        nameof(RemoteOpsTools.Mode),
        nameof(RemoteOpsTools.Exec),
    };

    /// <summary>
    /// Pure: does this environment value arm the gate? Accepts 1/true/yes/on, case- and
    /// whitespace-insensitive. Everything else (including null, empty, "0", "false") is closed.
    /// </summary>
    public static bool IsOpen(string? value)
    {
        var v = (value ?? string.Empty).Trim().ToLowerInvariant();
        return v is "1" or "true" or "yes" or "on";
    }

    /// <summary>
    /// Pure: the refusal string when the gate is closed, or null when the call may proceed.
    /// Says what to do rather than just no -- a refusal that leaves the operator guessing gets
    /// worked around, and the workaround is the exec tool.
    /// </summary>
    internal static string? Check(bool gateOpen, string toolName, string gateEnv, string hostLabel,
                                  IEnumerable<string> readOnlyTools)
    {
        if (gateOpen) return null;
        return $"REFUSED (mutate gate closed): {toolName} changes {hostLabel}, and the " +
               $"{gateEnv} gate is not armed. This surface's policy is that the model reads and " +
               "proposes while a human arms the acting — the same session can ingest arbitrary " +
               "third-party web text, so always-armed mutation is one injected sentence from a " +
               "production change.\n" +
               "PROPOSE the exact change instead, and let the operator arm it:\n" +
               $"  1. PowerShell: [Environment]::SetEnvironmentVariable('{gateEnv}','1','User')\n" +
               "  2. Fully restart the MCP client (the server reads the value once, at start).\n" +
               "Read-only tools still work right now — " + string.Join(", ", readOnlyTools) +
               " — use those to diagnose.";
    }
}
