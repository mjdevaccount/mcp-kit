namespace Mcp.Servers.RemoteOps.Tests;

using System.Net;
using System.Net.Sockets;
using Mcp.Servers.RemoteOps;
using ModelContextProtocol;

/// <summary>
/// A client that rewrites a stale secret into the server's spawn env must not win: the token file
/// wins over env, per request.
/// </summary>
public sealed class OpsCredentialSourceTests : IDisposable
{
    private readonly string _dir = Directory.CreateTempSubdirectory("edgeops-creds-").FullName;
    private string TokenPath => Path.Combine(_dir, "token.txt");

    public void Dispose() => Directory.Delete(_dir, recursive: true);

    private static readonly Dictionary<string, string> StaleEnv = new()
    {
        ["CF_ACCESS_CLIENT_ID"] = "env-id",
        ["CF_ACCESS_CLIENT_SECRET"] = "env-STALE-secret",
        ["OPS_API_KEY"] = "env-key",
        ["OPS_API_BASE"] = "https://env.example/",
    };

    private static readonly EndpointOptions Names = TestOptions.Value.Endpoint;

    private static OpsApiClient Client(OpsCredentialSource src)
        => new(src.Resolve, Names, "Fix it.", "adhoc");

    private static string? Env(IReadOnlyDictionary<string, string> d, string k) => d.TryGetValue(k, out var v) ? v : null;

    private void WriteToken(string secret, DateTime? mtime = null, string apiKey = "file-key")
    {
        File.WriteAllText(TokenPath,
            "CF_ACCESS_CLIENT_ID=file-id\n" +
            $"CF_ACCESS_CLIENT_SECRET={secret}\n" +
            "SERVICE_TOKEN_ID=00000000-0000-0000-0000-000000000000\n" +
            $"OPS_API_KEY={apiKey}\n" +
            "OPS_API_BASE=https://file.example/\n");
        if (mtime is not null) File.SetLastWriteTimeUtc(TokenPath, mtime.Value);
    }

    [Fact]
    public void Token_file_wins_over_a_stale_env()
    {
        WriteToken("file-LIVE-secret");
        var c = new OpsCredentialSource(TokenPath, k => Env(StaleEnv, k), Names).Resolve();
        Assert.Equal("file-id", c.CfId);
        Assert.Equal("file-LIVE-secret", c.CfSecret);
        Assert.Equal("file-key", c.ApiKey);
        Assert.Equal("https://file.example", c.BaseUrl);
        Assert.Equal("token file", c.Source);
    }

    [Fact]
    public void A_rotation_mid_process_is_used_by_the_next_call()
    {
        var t0 = DateTime.UtcNow.AddMinutes(-5);
        WriteToken("secret-ONE", t0);
        var src = new OpsCredentialSource(TokenPath, k => Env(StaleEnv, k), Names);
        Assert.Equal("secret-ONE", src.Resolve().CfSecret);

        WriteToken("secret-TWO", t0.AddSeconds(30));   // same length, so only the mtime moved
        Assert.Equal("secret-TWO", src.Resolve().CfSecret);
    }

    [Fact]
    public void An_unchanged_file_is_not_reparsed()
    {
        // The other direction of the cache: same stamp -> the parsed layer is reused. Rewrite the
        // bytes but restore the old mtime and keep the length; a re-read would see the new value.
        var t0 = DateTime.UtcNow.AddMinutes(-5);
        WriteToken("secret-AAA", t0);
        var src = new OpsCredentialSource(TokenPath, k => null, Names);
        Assert.Equal("secret-AAA", src.Resolve().CfSecret);
        WriteToken("secret-BBB", t0);
        Assert.Equal("secret-AAA", src.Resolve().CfSecret);
    }

    [Fact]
    public void A_missing_file_falls_back_to_env_and_says_so()
    {
        var c = new OpsCredentialSource(TokenPath, k => Env(StaleEnv, k), Names).Resolve();
        Assert.Equal("env-STALE-secret", c.CfSecret);
        Assert.Equal("https://env.example", c.BaseUrl);
        Assert.StartsWith("env (no token file at ", c.Source);
    }

    [Fact]
    public void A_malformed_file_falls_back_to_env_and_names_the_failure()
    {
        File.WriteAllText(TokenPath, "this line has no equals sign\n");
        var c = new OpsCredentialSource(TokenPath, k => Env(StaleEnv, k), Names).Resolve();
        Assert.Equal("env-STALE-secret", c.CfSecret);
        Assert.StartsWith("env (token file unreadable: ", c.Source);
    }

    [Fact]
    public void A_key_missing_from_the_file_comes_from_env_and_the_source_is_mixed()
    {
        WriteToken("file-LIVE-secret", apiKey: "");
        var c = new OpsCredentialSource(TokenPath, k => Env(StaleEnv, k), Names).Resolve();
        Assert.Equal("file-LIVE-secret", c.CfSecret);
        Assert.Equal("env-key", c.ApiKey);
        Assert.Equal("token file + env", c.Source);
    }

    [Fact]
    public void Nothing_anywhere_defaults_the_base_and_leaves_creds_empty()
    {
        var c = new OpsCredentialSource(TokenPath, _ => null, Names).Resolve();
        Assert.Equal(Names.DefaultBaseUrl, c.BaseUrl);
        Assert.Equal("", c.CfSecret);
        Assert.StartsWith("nothing", c.Source);
    }

    // ── end to end: the header actually SENT is the file's, and a refusal names the source ──

    [Fact]
    public async Task The_request_carries_the_file_secret_not_the_stale_env()
    {
        using var listener = SecretCheckingListener("file-LIVE-secret", out var baseUrl);
        File.WriteAllText(TokenPath,
            $"CF_ACCESS_CLIENT_ID=file-id\nCF_ACCESS_CLIENT_SECRET=file-LIVE-secret\nOPS_API_KEY=k\nOPS_API_BASE={baseUrl}\n");
        var api = Client(new OpsCredentialSource(TokenPath, k => Env(StaleEnv, k), Names));
        Assert.Equal("{\"ok\":true}", await api.GetAsync("/ops/health", 10, TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task With_only_the_stale_env_the_refusal_names_env_as_the_source()
    {
        // The other direction: the listener only accepts the live secret, the file is absent, the
        // env is stale -> a 403 tool error that says where the creds came from.
        using var listener = SecretCheckingListener("file-LIVE-secret", out var baseUrl);
        var env = new Dictionary<string, string>(StaleEnv) { ["OPS_API_BASE"] = baseUrl };
        var api = Client(new OpsCredentialSource(TokenPath, k => Env(env, k), Names));
        var ex = await Assert.ThrowsAsync<McpException>(() => api.GetAsync("/ops/health", 10, TestContext.Current.CancellationToken));
        Assert.Contains("HTTP 403", ex.Message);
        Assert.Contains("Credentials resolved from: env (no token file at ", ex.Message);
        Assert.DoesNotContain("env-STALE-secret", ex.Message);
    }

    private static HttpListener SecretCheckingListener(string acceptSecret, out string baseUrl)
    {
        var probe = new TcpListener(IPAddress.Loopback, 0);
        probe.Start();
        var port = ((IPEndPoint)probe.LocalEndpoint).Port;
        probe.Stop();
        baseUrl = $"http://127.0.0.1:{port}";
        var listener = new HttpListener();
        listener.Prefixes.Add(baseUrl + "/");
        listener.Start();
        _ = Task.Run(async () =>
        {
            while (listener.IsListening)
            {
                HttpListenerContext ctx;
                try { ctx = await listener.GetContextAsync(); } catch { return; }
                var ok = ctx.Request.Headers["CF-Access-Client-Secret"] == acceptSecret;
                ctx.Response.StatusCode = ok ? 200 : 403;
                var bytes = System.Text.Encoding.UTF8.GetBytes(ok ? "{\"ok\":true}" : "<html>Cloudflare Access</html>");
                await ctx.Response.OutputStream.WriteAsync(bytes);
                ctx.Response.Close();
            }
        });
        return listener;
    }
}
