namespace Mcp.Servers.RemoteOps.Tests;

using System.Reflection;
using Mcp.Servers.RemoteOps;
using ModelContextProtocol.Server;

/// <summary>
/// ONE IDEA, ONE PARAMETER NAME, ACROSS THE WHOLE SERVER.
///
/// WHY THIS TEST EXISTS, 2026-09-06. The transcript audit (mcp/scripts/tool-usage-audit.py) read
/// 30 days of tool calls and found the service tool rejecting five calls with a -32602
/// validation error. The cause was not a caller mistake in any useful sense: every neighbouring
/// tool — Logs, Deploy, Rollback — takes <c>service</c> for exactly this concept, and
/// Service alone took <c>name</c>. The caller was being consistent; the schema was not.
///
/// A parameter name is an API surface. When one idea carries two names inside one server, the
/// defect never appears as a build error or a failing assertion — it appears as somebody else's
/// mistake, repeatedly, in a place nobody is looking. The rename fixed the instance; this fixes
/// the class, because nothing else here would notice the next tool that reintroduces it.
///
/// WHAT IT DOES NOT DO. It does not police the vocabulary of the whole repo or invent a house
/// style: it asserts only that the specific synonym pairs already known to have collided cannot
/// both appear in this server's tool surface. A rule broader than its evidence would fail on the
/// first legitimate exception and be waived into uselessness.
/// </summary>
public class ParameterNamingTests
{
    /// <summary>Names that mean the same thing here. Both halves of a pair must never coexist.</summary>
    public static TheoryData<string, string> SynonymPairs() => new()
    {
        // The live collision: Logs(service) beside Service(action, name).
        { "service", "name" },
        // Same shape, seen in the Gemini server: GeminiQuery(prompt) beside
        // GeminiReadUrl(urls, question). Asserted here too so the rule travels with the pattern
        // rather than with the one file that happened to break first.
        { "prompt", "question" },
    };

    private static IEnumerable<MethodInfo> ToolMethods() =>
        typeof(RemoteOpsTools)
            .GetMethods(BindingFlags.Public | BindingFlags.Instance | BindingFlags.DeclaredOnly)
            .Where(m => m.GetCustomAttribute<McpServerToolAttribute>() is not null);

    [Fact]
    public void ThereIsAToolSurfaceToCheck()
    {
        // A reflection-driven test that silently matches nothing PASSES, which is the exact
        // failure this suite exists to prevent elsewhere. Assert the corpus is non-empty first.
        Assert.NotEmpty(ToolMethods());
    }

    [Theory]
    [MemberData(nameof(SynonymPairs))]
    public void OneConceptDoesNotCarryTwoParameterNames(string preferred, string rejected)
    {
        var offenders = ToolMethods()
            .Where(m => m.GetParameters().Any(
                p => string.Equals(p.Name, rejected, StringComparison.Ordinal)))
            .Select(m => m.Name)
            .ToList();

        Assert.True(offenders.Count == 0,
            $"these tools take '{rejected}' where the rest of the server takes '{preferred}': "
            + string.Join(", ", offenders)
            + ". A caller writing the consistent name gets a -32602 and reads it as their own "
            + "error. Rename the parameter; if the wire contract downstream uses the other name, "
            + "keep that in the request body and leave the tool schema consistent.");
    }
}
