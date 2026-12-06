namespace Mcp.Servers.RemoteOps.Tests;

using System.Collections.Concurrent;
using System.Net;
using System.Net.Sockets;
using System.Text.Json;
using Mcp.Servers.RemoteOps;

/// <summary>
/// A control plane may fence /ops/exec itself (off | observe | enforce). Three client duties follow, pinned here both directions:
///   1. the host's refusals (423 {fenced}, 503 {blind}) read as this client's own refusal text,
///      and nothing else does (a Cloudflare 503, a 200, a 423 without the flag);
///   2. Diagnose / DeployStatus use the dedicated GET routes the fence never refuses, and
///      fall back to /ops/exec ONLY when the route cannot answer (an older ops-api's 404, or a
///      Cloudflare edge rejection) — so client and server land in either order;
///   3. the emergency reason four tools accept actually leaves the client (it never did).
/// </summary>
public class ServerFenceTests
{
    private const string NotFound = "{\"detail\":\"Not Found\"}";
    private const string FenceOpen = "{\"ok\":true,\"allowed\":true}";

    // ── 1. the host's refusals ────────────────────────────────────────────────
    [Fact]
    public void A_423_fenced_reads_as_the_market_hours_refusal_with_the_box_s_reason()
    {
        var msg = SessionFence.FromServer(423,
            "{\"ok\":false,\"fenced\":true,\"tier\":\"adhoc\",\"reason\":\"inside the session\",\"next_open_window\":\"2026-11-12T21:35:00Z\"}", "adhoc");
        Assert.NotNull(msg);
        Assert.StartsWith("REFUSED: market hours", msg);
        Assert.Contains("'adhoc' (inside the session)", msg);
        Assert.Contains("Next allowed: 2026-11-12T21:35:00Z", msg);
        Assert.Contains("emergency=", msg);
        Assert.Contains("Refused by the host itself", msg);
    }

    [Fact]
    public void A_503_blind_reads_as_a_fail_closed_refusal()
    {
        var msg = SessionFence.FromServer(503,
            "{\"ok\":false,\"blind\":true,\"tier\":\"adhoc\",\"output\":\"could not determine the market state\"}", "adhoc");
        Assert.NotNull(msg);
        Assert.StartsWith("REFUSED: market state unknown", msg);
        Assert.Contains("fails closed", msg);
        Assert.Contains("emergency=", msg);
    }

    [Theory]
    [InlineData(423, "{\"ok\":false}")]                                  // no fenced flag
    [InlineData(423, "{\"ok\":false,\"fenced\":false}")]
    [InlineData(503, "error code: 503")]                                 // Cloudflare's own
    [InlineData(503, "<html><body>cloudflare Ray ID: x</body></html>")]
    [InlineData(503, "{\"ok\":false,\"fenced\":true}")]                  // flag of the other status
    [InlineData(200, "{\"ok\":true,\"fenced\":true}")]
    [InlineData(502, "{\"ok\":false,\"blind\":true}")]
    [InlineData(423, "not json")]
    [InlineData(423, "")]
    public void Anything_else_is_not_a_box_refusal(int status, string body)
        => Assert.Null(SessionFence.FromServer(status, body, "adhoc"));

    // ── 2. when to fall back to /ops/exec (pure) ─────────────────────────────
    [Theory]
    [InlineData("ERROR (HTTP 404) — no such route on the ops-api: {\"detail\":\"Not Found\"}", true)]
    [InlineData("ERROR (HTTP 502) — REJECTED AT CLOUDFLARE, the request never reached the host. x: error code: 502", true)]
    [InlineData("ERROR (HTTP 404) — no such route on the ops-api: {\"detail\":\"no such job\"}", false)]
    [InlineData("ERROR (HTTP 400): {\"detail\":\"no such deploy job: x\"}", false)]  // the new route's missing job
    [InlineData("ERROR (HTTP 502) — bad gateway (the tunnel or ops-api may be down): boom", false)]
    [InlineData("EXIT 3 — the command ran on the host and exited nonzero", false)]
    [InlineData("{\"ok\":true,\"output\":\"x\"}", false)]
    [InlineData("", false)]
    public void Falls_back_only_when_the_route_cannot_answer(string reply, bool expected)
        => Assert.Equal(expected, OpsApiClient.NeedsExecFallback(reply));

    // ── 2. end to end against a local listener ───────────────────────────────
    [Fact]
    public async Task Diagnose_reads_GET_ops_diagnose_and_never_touches_exec()
    {
        using var box = new FakeBox { ["GET /ops/diagnose"] = (200, "{\"ok\":true,\"output\":\"LIVE\"}") };
        var r = await box.Tools().Diagnose(TestContext.Current.CancellationToken);
        Assert.Contains("LIVE", r);
        Assert.DoesNotContain("NOTE:", r);
        Assert.DoesNotContain(box.Seen, s => s.Path == "/ops/exec");
    }

    [Fact]
    public async Task Diagnose_on_an_old_ops_api_falls_back_to_exec_and_says_so()
    {
        using var box = new FakeBox { ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"LIVE via exec\"}") };
        var r = await box.Tools().Diagnose(TestContext.Current.CancellationToken);
        Assert.StartsWith("NOTE: this ops-api has no /ops/diagnose", r);
        Assert.Contains("LIVE via exec", r);
        var exec = Assert.Single(box.Seen, s => s.Path == "/ops/exec");
        Assert.Contains(TestOptions.Value.Legacy.DiagnoseCommand!, exec.Body);
    }

    [Fact]
    public async Task DeployStatus_reads_GET_ops_jobs_id_with_the_tail()
    {
        const string id = "20261112T201500123-deploy-service";
        using var box = new FakeBox { [$"GET /ops/jobs/{id}"] = (200, "{\"ok\":true,\"status\":\"success\"}") };
        var r = await box.Tools().DeployStatus(id, 1234, TestContext.Current.CancellationToken);
        Assert.Contains("success", r);
        var get = Assert.Single(box.Seen);
        Assert.Equal($"/ops/jobs/{id}?log_tail=1234", get.PathAndQuery);
    }

    [Fact]
    public async Task DeployStatus_a_missing_job_on_the_new_route_is_NOT_a_fallback()
    {
        using var box = new FakeBox { ["GET /ops/jobs/nope"] = (400, "{\"detail\":\"no such deploy job: nope\"}") };
        var r = await box.Tools().DeployStatus("nope", ct: TestContext.Current.CancellationToken);
        Assert.Contains("no such deploy job", r);
        Assert.DoesNotContain(box.Seen, s => s.Path == "/ops/exec");
    }

    [Fact]
    public async Task DeployStatus_on_an_old_ops_api_reads_the_job_files_over_exec()
    {
        const string id = "20261112T201500123-deploy-service";
        using var box = new FakeBox { ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"status: running\"}") };
        var r = await box.Tools().DeployStatus(id, ct: TestContext.Current.CancellationToken);
        Assert.StartsWith("NOTE: this ops-api has no /ops/jobs/{id}", r);
        Assert.Contains("status: running", r);
        var exec = Assert.Single(box.Seen, s => s.Path == "/ops/exec");
        Assert.Contains(id, exec.Body);
    }

    [Fact]
    public async Task DeployStatus_rejected_at_the_edge_falls_back_too()
    {
        const string id = "20261112T201500123-deploy-service";
        using var box = new FakeBox
        {
            [$"GET /ops/jobs/{id}"] = (502, "error code: 502"),
            ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"status: success\"}"),
        };
        var r = await box.Tools().DeployStatus(id, ct: TestContext.Current.CancellationToken);
        Assert.StartsWith("NOTE: /ops/jobs/{id} was rejected at the Cloudflare edge", r);
        Assert.Contains("status: success", r);
    }

    // A WAF rule answers 403 "error code: 1020". That went through AuthFailure, which THREW, so
    // WithFallbackAsync never saw a reply and the read failed outright (review round 1, 5667db2).
    [Fact]
    public async Task DeployStatus_a_WAF_403_on_the_route_falls_back_to_exec()
    {
        const string id = "20261112T201500123-deploy-service";
        using var box = new FakeBox
        {
            [$"GET /ops/jobs/{id}"] = (403, "error code: 1020"),
            ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"status: success\"}"),
        };
        var r = await box.Tools().DeployStatus(id, ct: TestContext.Current.CancellationToken);
        Assert.StartsWith("NOTE: /ops/jobs/{id} was rejected at the Cloudflare edge (403", r);
        Assert.Contains("status: success", r);
        Assert.Single(box.Seen, s => s.Path == "/ops/exec");
    }

    [Fact]
    public async Task Diagnose_a_WAF_403_on_the_route_falls_back_to_exec()
    {
        using var box = new FakeBox
        {
            ["GET /ops/diagnose"] = (403, "error code: 1010"),
            ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"LIVE via exec\"}"),
        };
        var r = await box.Tools().Diagnose(TestContext.Current.CancellationToken);
        Assert.StartsWith("NOTE: /ops/diagnose was rejected at the Cloudflare edge (403", r);
        Assert.Contains("LIVE via exec", r);
    }

    // The other direction: a CREDENTIAL 403 (Access judged the token) still throws -- falling back
    // to /ops/exec with the same token would only hide it -- and so does a WAF 403 on /ops/exec itself.
    [Fact]
    public async Task A_credential_403_on_the_route_still_throws_and_never_touches_exec()
    {
        using var box = new FakeBox
        {
            ["GET /ops/diagnose"] = (403, "{\"detail\":\"Forbidden\"}"),
            ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"should not be read\"}"),
        };
        var ex = await Assert.ThrowsAsync<ModelContextProtocol.McpException>(() => box.Tools().Diagnose(TestContext.Current.CancellationToken));
        Assert.IsNotType<EdgeRejectedException>(ex);
        Assert.Contains("credential", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain(box.Seen, s => s.Path == "/ops/exec");
    }

    [Fact]
    public async Task A_WAF_403_on_exec_itself_is_still_a_tool_error()
    {
        using var box = new FakeBox { ["POST /ops/exec"] = (403, "error code: 1020") };
        var ex = await Assert.ThrowsAsync<EdgeRejectedException>(() => box.Tools().Exec("echo hi", 10, ct: TestContext.Current.CancellationToken));
        Assert.Contains(OpsApiClient.EdgeRejected, ex.Message);
    }

    // ── 1 + 3. Exec: the reason in the body, the box's refusal mapped ─────
    [Fact]
    public async Task Exec_sends_the_trimmed_reason_in_the_body()
    {
        using var box = new FakeBox { ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"hi\"}") };
        await box.Tools().Exec("echo hi", 10, "  pg down  ", TestContext.Current.CancellationToken);
        using var doc = JsonDocument.Parse(Assert.Single(box.Seen).Body);
        Assert.Equal("pg down", doc.RootElement.GetProperty("emergency").GetString());
        Assert.Equal("echo hi", doc.RootElement.GetProperty("command").GetString());
        Assert.DoesNotContain("emergency", Assert.Single(box.Seen).PathAndQuery);  // never the URL
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    public async Task Exec_a_blank_reason_is_sent_as_none(string blank)
    {
        using var box = new FakeBox { ["POST /ops/exec"] = (200, "{\"ok\":true,\"output\":\"hi\"}") };
        await box.Tools().Exec("echo hi", 10, blank, TestContext.Current.CancellationToken);
        using var doc = JsonDocument.Parse(Assert.Single(box.Seen).Body);
        Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("emergency").ValueKind);
    }

    [Fact]
    public async Task Exec_the_box_s_423_reads_as_the_market_hours_refusal()
    {
        using var box = new FakeBox
        {
            ["POST /ops/exec"] = (423, "{\"ok\":false,\"fenced\":true,\"tier\":\"adhoc\",\"reason\":\"session\"}"),
        };
        var r = await box.Tools().Exec("echo hi", ct: TestContext.Current.CancellationToken);
        Assert.StartsWith("REFUSED: market hours", r);
        Assert.DoesNotContain("HTTP 423", r);
    }

    [Fact]
    public async Task Exec_the_box_s_503_blind_reads_as_fail_closed_not_as_an_outage()
    {
        using var box = new FakeBox { ["POST /ops/exec"] = (503, "{\"ok\":false,\"blind\":true,\"tier\":\"adhoc\"}") };
        var r = await box.Tools().Exec("echo hi", ct: TestContext.Current.CancellationToken);
        Assert.StartsWith("REFUSED: market state unknown", r);
        Assert.DoesNotContain("bad gateway", r);
    }

    // ── 3. the three query-string verbs ──────────────────────────────────────
    [Fact]
    public async Task Service_EdgeMode_EdgeUiDeploy_forward_the_reason_as_a_query_param()
    {
        using var box = new FakeBox
        {
            ["POST /ops/service/restart"] = (200, "{\"ok\":true}"),
            ["POST /ops/mode/dormant"] = (200, "{\"ok\":true}"),
            ["POST /ops/ui-deploy"] = (200, "{\"ok\":true}"),
        };
        var t = box.Tools();
        await t.Service("restart", "worker", " site down ", TestContext.Current.CancellationToken);
        await t.Mode("dormant", "site down", TestContext.Current.CancellationToken);
        await t.UiDeploy("site down", TestContext.Current.CancellationToken);
        Assert.Equal("/ops/service/restart?name=worker&emergency=site%20down", box.Seen[0].PathAndQuery);
        Assert.Equal("/ops/mode/dormant?emergency=site%20down", box.Seen[1].PathAndQuery);
        Assert.Equal("/ops/ui-deploy?emergency=site%20down", box.Seen[2].PathAndQuery);
    }

    [Fact]
    public async Task No_reason_no_param()
    {
        using var box = new FakeBox
        {
            ["POST /ops/service/restart"] = (200, "{\"ok\":true}"),
            ["POST /ops/mode/live"] = (200, "{\"ok\":true}"),
            ["POST /ops/ui-deploy"] = (200, "{\"ok\":true}"),
        };
        var t = box.Tools();
        await t.Service("restart", "worker", "   ", TestContext.Current.CancellationToken);
        await t.Mode("live", ct: TestContext.Current.CancellationToken);
        await t.UiDeploy(ct: TestContext.Current.CancellationToken);
        Assert.All(box.Seen, s => Assert.DoesNotContain("emergency", s.PathAndQuery));
    }

    [Fact]
    public void No_tool_description_claims_more_than_the_box_does()
    {
        // "Logged + pushed to the operator" was true of Deploy only: four tools said it while
        // the reason never left the client. Each now names where the reason goes.
        foreach (var m in typeof(RemoteOpsTools).GetMethods())
            foreach (var p in m.GetParameters())
            {
                var d = p.GetCustomAttributes(typeof(System.ComponentModel.DescriptionAttribute), false)
                    .Cast<System.ComponentModel.DescriptionAttribute>().FirstOrDefault()?.Description ?? "";
                if (p.Name != "emergency" || m.Name == nameof(RemoteOpsTools.Deploy)) continue;
                Assert.DoesNotContain("Logged + pushed", d);
                Assert.Contains("Sent ", d);
            }
    }

    /// <summary>A recording ops-api: routes by "METHOD /path"; anything unrouted answers FastAPI's
    /// own 404 (an older ops-api). Every request is kept with its query and body.</summary>
    private sealed class FakeBox : IDisposable, System.Collections.IEnumerable
    {
        private readonly HttpListener _listener = new();
        private readonly ConcurrentDictionary<string, (int, string)> _routes = new();
        private readonly List<Req> _seen = [];
        public string BaseUrl { get; }

        public sealed record Req(string Method, string Path, string PathAndQuery, string Body);

        public List<Req> Seen { get { lock (_seen) return [.. _seen]; } }

        public (int, string) this[string key] { set => _routes[key] = value; }

        public FakeBox()
        {
            var probe = new TcpListener(IPAddress.Loopback, 0);
            probe.Start();
            var port = ((IPEndPoint)probe.LocalEndpoint).Port;
            probe.Stop();
            BaseUrl = $"http://127.0.0.1:{port}";
            _listener.Prefixes.Add(BaseUrl + "/");
            _listener.Start();
            _ = Task.Run(Serve);
        }

        private async Task Serve()
        {
            while (_listener.IsListening)
            {
                HttpListenerContext ctx;
                try { ctx = await _listener.GetContextAsync(); } catch { return; }
                using var reader = new StreamReader(ctx.Request.InputStream);
                var body = await reader.ReadToEndAsync();
                var path = ctx.Request.Url!.AbsolutePath;
                if (path == TestOptions.Fence.Path)
                {
                    await Reply(ctx, 200, FenceOpen);   // the client-side guard's ask: open
                    continue;
                }
                lock (_seen) _seen.Add(new Req(ctx.Request.HttpMethod, path, ctx.Request.RawUrl!, body));
                var (status, text) = _routes.TryGetValue($"{ctx.Request.HttpMethod} {path}", out var r)
                    ? r : (404, NotFound);
                await Reply(ctx, status, text);
            }
        }

        private static async Task Reply(HttpListenerContext ctx, int status, string text)
        {
            ctx.Response.StatusCode = status;
            var bytes = System.Text.Encoding.UTF8.GetBytes(text);
            await ctx.Response.OutputStream.WriteAsync(bytes);
            ctx.Response.Close();
        }

        public RemoteOpsTools Tools()
            => new(TestOptions.Value, new OpsApiClient(BaseUrl, "id.access", "secret", "key"), mutateAllowed: true);

        public System.Collections.IEnumerator GetEnumerator() => _routes.GetEnumerator();

        public void Dispose() => _listener.Stop();
    }
}
