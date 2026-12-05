namespace Mcp.Servers.Gemini.Tests;

using System.Reflection;
using Mcp.Servers.Gemini;
using ModelContextProtocol.Server;

/// <summary>
/// ONE IDEA, ONE PARAMETER NAME — the Gemini half.
///
/// WHY A COPY PER SERVER ASSEMBLY. A reflection-scoped test's blast radius is its ASSEMBLY: a
/// sibling copy of this rule once reflected over another server's tool class only, so the Gemini
/// pair was scanned against an assembly that could never contain it -- zero matches, green forever.
/// A rule about two assemblies needs a copy in each, and a mutation proof has to be applied on the
/// side it claims coverage for. The copies deliberately share no base class or linked file: a shared
/// helper makes it possible to disable both halves in one edit.
/// </summary>
public class ParameterNamingTests
{
    /// <summary>Names that mean the same thing here. Both halves must never coexist.</summary>
    public static TheoryData<string, string> SynonymPairs() => new()
    {
        // The live collision: GeminiQuery(prompt) beside GeminiReadUrl(urls, question), which
        // rejected five real calls with -32602 because the caller wrote `prompt`.
        { "prompt", "question" },
        // The same pair every server's copy of this rule carries.
        { "service", "name" },
    };

    private static IEnumerable<MethodInfo> ToolMethods() =>
        typeof(GeminiTools)
            .GetMethods(BindingFlags.Public | BindingFlags.Instance | BindingFlags.DeclaredOnly)
            .Where(m => m.GetCustomAttribute<McpServerToolAttribute>() is not null);

    [Fact]
    public void ThereIsAToolSurfaceToCheck()
    {
        // A reflection-driven test that silently matches nothing PASSES — which is precisely how
        // a sibling copy of this rule went green on a pair it could not see. Assert the corpus
        // is non-empty before trusting any result derived from it.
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
            $"these Gemini tools take '{rejected}' where the rest of the surface takes "
            + $"'{preferred}': {string.Join(", ", offenders)}. A caller writing the consistent "
            + "name gets a -32602 and reads it as their own error. Rename the parameter; if a "
            + "downstream contract uses the other name, keep that in the request body and leave "
            + "the tool schema consistent.");
    }
}
