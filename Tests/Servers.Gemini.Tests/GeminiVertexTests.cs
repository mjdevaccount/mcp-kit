namespace Mcp.Servers.Gemini.Tests;

using Mcp.Servers.Gemini;

/// <summary>
/// Model-alias resolution — the exact surface that broke when Google's *-latest
/// AI-Studio aliases started 404ing on Vertex Express (fix 9f8e47a). These pin the
/// default + alias map so a regression is caught at build time, not live.
/// </summary>
public class GeminiVertexTests
{
    /// <summary>Construct with a controlled GEMINI_DEFAULT_MODEL, restoring the env after.</summary>
    private static GeminiVertex WithDefaultModelEnv(string? value)
    {
        var prev = Environment.GetEnvironmentVariable("GEMINI_DEFAULT_MODEL");
        try
        {
            Environment.SetEnvironmentVariable("GEMINI_DEFAULT_MODEL", value);
            return new GeminiVertex();
        }
        finally
        {
            Environment.SetEnvironmentVariable("GEMINI_DEFAULT_MODEL", prev);
        }
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("flash")]
    [InlineData("auto")]
    [InlineData(" Flash ")] // trimmed + case-insensitive
    public void Defaultish_aliases_resolve_to_fallback_when_no_env(string? alias)
    {
        var v = WithDefaultModelEnv(null);
        Assert.Equal(GeminiVertex.FallbackModel, v.ResolveModel(alias));
    }

    [Fact]
    public void Env_override_wins_for_default_aliases()
    {
        var v = WithDefaultModelEnv("gemini-9.9-custom");
        Assert.Equal("gemini-9.9-custom", v.ResolveModel("flash"));
        Assert.Equal("gemini-9.9-custom", v.ResolveModel(null));
        // but explicit ids still pass through untouched
        Assert.Equal("gemini-2.5-pro", v.ResolveModel("gemini-2.5-pro"));
    }

    [Theory]
    [InlineData("flash-lite", "gemini-2.5-flash-lite")]
    [InlineData("pro", "gemini-2.5-pro")]
    [InlineData("gemini-2.5-pro", "gemini-2.5-pro")] // full id passthrough
    public void Named_aliases_and_full_ids_resolve(string alias, string expected)
    {
        var v = WithDefaultModelEnv(null);
        Assert.Equal(expected, v.ResolveModel(alias));
    }

    [Fact]
    public void Fallback_model_is_a_pinned_id_not_a_latest_alias()
    {
        // *-latest aliases 404 on Vertex Express — the fallback must never be one.
        Assert.DoesNotContain("latest", GeminiVertex.FallbackModel, StringComparison.OrdinalIgnoreCase);
        Assert.StartsWith("gemini-", GeminiVertex.FallbackModel);
    }
}
