namespace Mcp.Servers.RemoteOps.Tests;

using Mcp.Servers.RemoteOps;

/// <summary>
/// The client half of audit mcp-007: both auth layers are required, and a missing one is reported
/// as a configuration error before a doomed request goes out. Pure — no HTTP, no env mutation.
/// </summary>
public class OpsApiAuthConfigTests
{
    [Fact]
    public void Fully_configured_is_null()
        => Assert.Null(OpsApiClient.ValidateAuthConfig("id", "secret", "key", new EndpointOptions(), "Fix it."));

    [Theory]
    [InlineData("", "secret", "key", "CF_ACCESS_CLIENT_ID")]
    [InlineData("id", "", "key", "CF_ACCESS_CLIENT_SECRET")]
    [InlineData("id", "secret", "", "OPS_API_KEY")]
    [InlineData("   ", "secret", "key", "CF_ACCESS_CLIENT_ID")]
    public void Each_missing_variable_is_named(string id, string secret, string key, string expected)
    {
        var msg = OpsApiClient.ValidateAuthConfig(id, secret, key, new EndpointOptions(), "Fix it.");
        Assert.NotNull(msg);
        Assert.StartsWith("ERROR:", msg);
        Assert.Contains(expected, msg);
    }

    [Fact]
    public void All_missing_variables_are_reported_at_once()
    {
        // Resolving these one 403 at a time — the behaviour this replaces — is the point.
        var msg = OpsApiClient.ValidateAuthConfig("", "", "", new EndpointOptions(), "Fix it.");
        Assert.NotNull(msg);
        Assert.Contains("CF_ACCESS_CLIENT_ID", msg);
        Assert.Contains("CF_ACCESS_CLIENT_SECRET", msg);
        Assert.Contains("OPS_API_KEY", msg);
    }

    [Fact]
    public void The_message_never_echoes_a_value()
    {
        var msg = OpsApiClient.ValidateAuthConfig("live-client-id", "", "live-api-key", new EndpointOptions(), "Fix it.");
        Assert.NotNull(msg);
        Assert.DoesNotContain("live-client-id", msg);
        Assert.DoesNotContain("live-api-key", msg);
    }
}
