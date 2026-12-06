namespace Mcp.Servers.RemoteOps.Tests;

using System.IO.Pipelines;
using System.Net;
using System.Net.Sockets;
using Mcp.Servers.RemoteOps;
using ModelContextProtocol.Client;
using ModelContextProtocol.Protocol;
using ModelContextProtocol.Server;

/// <summary>
/// 2026-10-20: a stale Cloudflare service-token secret 403'd every remote-ops call for hours, and each
/// came back as ordinary tool text with isError=false — so tool-usage-audit.py (which keys on
/// isError) counted every one as a success and nothing paged. A 401/403, and the missing-config
/// refusal, must reach the client as an MCP tool ERROR, and the ~37KB Access page must not.
/// </summary>
public class OpsApiAuthFailureTests
{
    // The shape of the live page fetched 2026-10-20 (curl with a bogus service token against
    // ops.example.com/ops/health -> 403, 37790 bytes), with the IP and AUD replaced and the
    // CSS/SVG bulk stood in for by padding.
    internal const string FakeAud = "aud0000000000000000000000000000000000000000000000000000000000fake";
    internal static readonly string AccessPage =
        "<!DOCTYPE html><html><head><title>Error ・ Cloudflare Access</title><style>"
        + new string('x', 30_000) + "</style></head><body>"
        + "<h1 class=\"Card-title\">Forbidden</h1>"
        + "<div class=\"responsive-info\">"
        + "<div class=\"info-group\">\n  <div class=\"info-label\">Status code:</div>\n  <div class=\"info-value\">403</div>\n</div>"
        + "<div class=\"info-group\">\n  <div class=\"info-label\">Ray ID:</div>\n  <div class=\"info-value\">a4db31384b9969df</div>\n</div>"
        + "<div class=\"info-group\">\n  <div class=\"info-label\">Your IP address:</div>\n  <div class=\"info-value\">203.0.113.9</div>\n</div>"
        + "<div class=\"info-group\">\n  <div class=\"info-label\">App AUD:</div>\n  <div class=\"info-value\">" + FakeAud + "</div>\n</div>"
        + "</div></body></html>";

    // ── pure: AuthFailure ────────────────────────────────────────────────────

    [Fact]
    public void Access_403_page_is_cut_to_ray_id_and_aud()
    {
        var msg = OpsApiClient.AuthFailure(403, "GET", "/ops/health", AccessPage);
        Assert.NotNull(msg);
        Assert.StartsWith("ERROR (HTTP 403)", msg);
        Assert.Contains("Ray ID a4db31384b9969df", msg);
        Assert.Contains("App AUD " + FakeAud, msg);
        Assert.Contains("CF_ACCESS_CLIENT_ID/CF_ACCESS_CLIENT_SECRET", msg);
        Assert.DoesNotContain("<", msg);
        Assert.DoesNotContain("203.0.113.9", msg);
        Assert.True(msg!.Length < 1000, $"auth error is {msg.Length} chars");
    }

    [Fact]
    public void Access_page_without_the_grid_says_absent_not_blank()
    {
        var msg = OpsApiClient.AuthFailure(403, "GET", "/ops/health", "<html>Cloudflare Access sign in</html>");
        Assert.Contains("Ray ID absent", msg);
        Assert.Contains("App AUD absent", msg);
    }

    [Fact]
    public void A_401_from_ops_api_keeps_its_short_body_and_names_the_api_key()
    {
        var msg = OpsApiClient.AuthFailure(401, "POST", "/ops/exec?x=1", "{\"detail\":\"bad key\"}");
        Assert.NotNull(msg);
        Assert.Contains("X-API-Key", msg);
        Assert.Contains("{\"detail\":\"bad key\"}", msg);
        Assert.Contains("POST /ops/exec —", msg); // query string dropped
    }

    [Fact]
    public void A_long_non_html_body_is_capped()
    {
        var msg = OpsApiClient.AuthFailure(403, "GET", "/ops/health", new string('y', 5000));
        Assert.Contains("(5000 bytes)", msg);
        Assert.True(msg!.Length < OpsApiClient.AuthBodyCap + 600);
    }

    [Theory]
    [InlineData("error code: 1010")]
    [InlineData("error code: 1020\n")]
    public void A_cloudflare_edge_403_is_an_error_but_not_a_credential_one(string body)
    {
        var msg = OpsApiClient.AuthFailure(403, "GET", "/ops/health", body);
        Assert.NotNull(msg);
        Assert.Contains("REJECTED AT CLOUDFLARE", msg);
        Assert.Contains("Not a credential failure", msg);
        Assert.DoesNotContain("register.ps1", msg);
    }

    [Fact]
    public async Task Cloudflare_edge_403_still_reaches_the_client_as_isError()
    {
        var r = await CallEdgeHealth(403, "error code: 1010", configured: true);
        Assert.True(r.IsError);
        Assert.Contains("1010", Text(r));
    }

    [Theory]
    [InlineData(200)]
    [InlineData(404)]
    [InlineData(500)]
    [InlineData(502)]
    public void Non_auth_statuses_are_not_auth_failures(int status)
        => Assert.Null(OpsApiClient.AuthFailure(status, "GET", "/ops/health", AccessPage));

    // ── end to end: a real MCP server + client, the tool against a local listener ──

    [Fact]
    public async Task Http_403_reaches_the_client_as_isError_with_the_trimmed_text()
    {
        var r = await CallEdgeHealth(403, AccessPage, configured: true);
        Assert.True(r.IsError, "a 403 must be isError=true");
        var text = Text(r);
        Assert.Contains("Ray ID a4db31384b9969df", text);
        Assert.True(text.Length < 1200, $"tool error is {text.Length} chars");
    }

    [Fact]
    public async Task Http_401_reaches_the_client_as_isError()
    {
        var r = await CallEdgeHealth(401, "{\"detail\":\"bad key\"}", configured: true);
        Assert.True(r.IsError);
        Assert.Contains("X-API-Key", Text(r));
    }

    [Fact]
    public async Task Missing_config_reaches_the_client_as_isError()
    {
        var r = await CallEdgeHealth(200, "{\"ok\":true}", configured: false);
        Assert.True(r.IsError);
        Assert.Contains("CF_ACCESS_CLIENT_SECRET", Text(r));
    }

    [Fact]
    public async Task Http_200_is_not_an_error()
    {
        // The other direction: the throw must not fire on a healthy answer.
        var r = await CallEdgeHealth(200, "{\"ok\":true}", configured: true);
        Assert.NotEqual(true, r.IsError);
        Assert.Equal("{\"ok\":true}", Text(r));
    }

    [Fact]
    public async Task Http_502_stays_ordinary_text()
    {
        // Only credential failures changed contract; a bad gateway keeps its hinted string.
        var r = await CallEdgeHealth(502, "error code: 502", configured: true);
        Assert.NotEqual(true, r.IsError);
        Assert.Contains("ERROR (HTTP 502)", Text(r));
    }

    private static string Text(CallToolResult r)
        => string.Concat(r.Content.OfType<TextContentBlock>().Select(b => b.Text));

    private static async Task<CallToolResult> CallEdgeHealth(int status, string body, bool configured)
    {
        using var listener = StartListener(status, body, out var baseUrl);
        var api = configured
            ? new OpsApiClient(baseUrl, "id.access", "secret", "key")
            : new OpsApiClient(baseUrl, "id.access", "", "key");
        var tools = new RemoteOpsTools(TestOptions.Value, api, mutateAllowed: false);
        var tool = McpServerTool.Create(typeof(RemoteOpsTools).GetMethod(nameof(RemoteOpsTools.Health))!, tools);

        var c2s = new Pipe();
        var s2c = new Pipe();
        var options = new McpServerOptions { ToolCollection = [tool] };
        await using var server = McpServer.Create(
            new StreamServerTransport(c2s.Reader.AsStream(), s2c.Writer.AsStream()), options);
        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var run = server.RunAsync(cts.Token);
        await using (var client = await McpClient.CreateAsync(
            new StreamClientTransport(c2s.Writer.AsStream(), s2c.Reader.AsStream()), cancellationToken: cts.Token))
        {
            var result = await client.CallToolAsync(tool.ProtocolTool.Name, cancellationToken: cts.Token);
            cts.Cancel();
            try { await run; } catch (OperationCanceledException) { }
            return result;
        }
    }

    private static HttpListener StartListener(int status, string body, out string baseUrl)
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
                ctx.Response.StatusCode = status;
                var bytes = System.Text.Encoding.UTF8.GetBytes(body);
                await ctx.Response.OutputStream.WriteAsync(bytes);
                ctx.Response.Close();
            }
        });
        return listener;
    }
}
