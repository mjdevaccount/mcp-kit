namespace Mcp.Servers.RemoteOps.Tests;

using Mcp.Servers.RemoteOps;

/// <summary>
/// Pure-logic tests for the remote-ops tools + the ops-api HTTP client's URL building. No live HTTP is
/// ever made — the transport is exercised end-to-end against the real ops-api separately.
/// </summary>
public class RemoteOpsToolsTests
{
    private static readonly string JobsDir = TestOptions.Value.Legacy.JobsDir!;

    // ── ValidateServiceAction ────────────────────────────────────────────────
    [Theory]
    [InlineData("start")]
    [InlineData("stop")]
    [InlineData("restart")]
    [InlineData("  ReStArT  ")]
    public void ValidateServiceAction_accepts_the_three_actions(string action)
    {
        Assert.Null(RemoteOpsTools.ValidateServiceAction(action, "service"));
    }

    [Theory]
    [InlineData("kill")]
    [InlineData("")]
    [InlineData("up")]
    public void ValidateServiceAction_rejects_other_actions(string action)
    {
        Assert.NotNull(RemoteOpsTools.ValidateServiceAction(action, "service"));
    }

    [Fact]
    public void ValidateServiceAction_rejects_empty_name()
    {
        Assert.NotNull(RemoteOpsTools.ValidateServiceAction("restart", "   "));
    }

    // ── OpsApiClient.Query ───────────────────────────────────────────────────
    [Fact]
    public void Query_empty_when_no_params()
    {
        Assert.Equal("", OpsApiClient.Query());
        Assert.Equal("", OpsApiClient.Query(("a", null), ("b", "")));
    }

    [Fact]
    public void Query_builds_and_escapes()
    {
        // spaces + special chars must be percent-encoded so the remote command stays one token
        var q = OpsApiClient.Query(("command", "docker ps | grep x"), ("timeout_seconds", "120"));
        Assert.Equal("?command=docker%20ps%20%7C%20grep%20x&timeout_seconds=120", q);
    }

    [Fact]
    public void Query_omits_null_and_empty_but_keeps_others()
    {
        var q = OpsApiClient.Query(("service", "service"), ("skip", ""), ("no_pull", "true"));
        Assert.Equal("?service=service&no_pull=true", q);
    }

    // ── OpsApiClient.Seg ─────────────────────────────────────────────────────
    [Fact]
    public void Seg_escapes_and_trims()
    {
        Assert.Equal("app-worker", OpsApiClient.Seg("  app-worker  "));
        Assert.Equal("a%2Fb", OpsApiClient.Seg("a/b"));
        Assert.Equal("", OpsApiClient.Seg(null));
    }

    // ── OpsApiClient shared HttpClient timeout ───────────────────────────────
    [Fact]
    public void Shared_HttpClient_timeout_is_infinite()
    {
        // HttpClient's default 100s Timeout would kill any call whose timeoutSeconds exceeds
        // ~100 (Service/Mode pass 180) while reporting the REQUESTED timeout in the
        // error string. The per-call linked CTS in SendAsync is the only deadline, so the
        // shared client's own Timeout must be infinite.
        Assert.Equal(Timeout.InfiniteTimeSpan, OpsApiClient.SharedClientTimeout);
    }

    // ── OpsApiClient base URL ────────────────────────────────────────────────
    [Fact]
    public void BaseUrl_defaults_from_config_and_trims_trailing_slash()
    {
        var names = TestOptions.Value.Endpoint;
        OpsApiClient Client(string? baseEnv) => new(
            OpsCredentialSource.From(names, k => k == names.BaseUrlEnv ? baseEnv : null).Resolve,
            names, "Fix it.", "adhoc");
        Assert.Equal(names.DefaultBaseUrl, Client(null).BaseUrl);
        Assert.Equal("https://example.test", Client("https://example.test/").BaseUrl);
    }

    // ── DeployStatus: must NOT use the WAF-blocked route ─────────────────
    //
    // ops-api serves this data at the /ops/deploy/status route, but the Cloudflare WAF refuses
    // that path: every call returned 502 while the box was healthy and every other tool worked,
    // so the documented way to follow a deploy could never succeed. These pin the workaround so a
    // future "simplification" back to the HTTP route reintroduces a permanently broken tool.

    [Fact]
    public void DeployStatus_command_never_uses_the_blocked_http_route()
    {
        var cmd = RemoteOpsTools.BuildDeployStatusCommand(JobsDir, "20260823T202050364-deploy-service", 4000);
        // Assembled, not written literally: naming the path in this file would trip the same WAF
        // rule on any request that happens to carry the source.
        var blocked = "/ops/" + "deploy/" + "status";
        Assert.DoesNotContain(blocked, cmd);
        Assert.Contains(JobsDir, cmd);
    }

    [Fact]
    public void DeployStatus_command_reads_all_three_job_files()
    {
        var cmd = RemoteOpsTools.BuildDeployStatusCommand(JobsDir, "20260823T202050364-deploy-service", 1234);
        Assert.Contains("/status", cmd);
        Assert.Contains("meta.json", cmd);
        Assert.Contains("tail -c 1234", cmd);
        // A job dir exists before meta.json is written; saying so beats an empty line.
        Assert.Contains("still running", cmd);
    }

    [Fact]
    public void DeployStatus_command_reports_a_missing_job_rather_than_succeeding_empty()
    {
        Assert.Contains("no such deploy job", RemoteOpsTools.BuildDeployStatusCommand(JobsDir, "nope", 100));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-5)]
    public void DeployStatus_command_falls_back_to_a_sane_tail(int bad)
    {
        Assert.Contains("tail -c 4000", RemoteOpsTools.BuildDeployStatusCommand(JobsDir, "x", bad));
    }

    [Theory]
    [InlineData("20260823T202050364-deploy-service")]
    [InlineData("a.b_c-1")]
    public void IsDeployId_accepts_real_job_ids(string id) => Assert.True(RemoteOpsTools.IsDeployId(id));

    [Theory]
    [InlineData("x; rm -rf /")]          // the id is interpolated into a shell command
    [InlineData("../../etc/passwd")]
    [InlineData("$(whoami)")]
    [InlineData("a b")]
    [InlineData("")]
    public void IsDeployId_rejects_anything_that_could_escape_the_shell(string id)
        => Assert.False(RemoteOpsTools.IsDeployId(id));

    // ── A WAF rejection must not be reported as an outage ────────────────────
    [Theory]
    [InlineData("error code: 502")]
    [InlineData("  error code: 1020\n")]
    public void CloudflareEdgeError_recognised(string body)
        => Assert.True(OpsApiClient.IsCloudflareEdgeError(body));

    [Theory]
    [InlineData("{\"error\":\"upstream refused\"}")]   // ops-api spoke — a real failure
    [InlineData("error code: not-a-number")]
    [InlineData("")]
    [InlineData(null)]
    public void CloudflareEdgeError_not_claimed_for_real_ops_api_failures(string? body)
        => Assert.False(OpsApiClient.IsCloudflareEdgeError(body));

    // ── On /ops/exec a 502 is usually the command's own nonzero exit ─────────
    // ops-api maps any nonzero exit to 502 and CF replaces the body with its page. Telling the
    // caller "WAF block, verify with any Exec call" when Exec IS the failing call was
    // self-contradictory (2026-09-25).
    [Theory]
    [InlineData("/ops/exec", "error code: 502")]
    [InlineData("ops/exec", "error code: 502")]
    public void HttpErrorHint_exec_502_names_the_nonzero_exit(string path, string body)
    {
        var hint = OpsApiClient.HttpErrorHint(502, path, body);
        Assert.Contains("EXITED NONZERO", hint);
        Assert.Contains("echo rc=$?", hint);
        Assert.DoesNotContain("any Exec call", hint);
        Assert.DoesNotContain("REJECTED AT CLOUDFLARE", hint);
    }

    [Theory]
    [InlineData("/ops/deploy/status?id=abc")]
    [InlineData("/ops/logs/app")]
    [InlineData("/ops/executor")]   // prefix, not the exec route
    public void HttpErrorHint_non_exec_cf_502_still_reads_as_waf(string path)
    {
        var hint = OpsApiClient.HttpErrorHint(502, path, "error code: 502");
        Assert.Contains("REJECTED AT CLOUDFLARE", hint);
        Assert.DoesNotContain("EXITED NONZERO", hint);
    }

    [Fact]
    public void HttpErrorHint_non_exec_non_cf_502_is_bad_gateway()
        => Assert.Contains("bad gateway", OpsApiClient.HttpErrorHint(502, "/ops/health", "{\"detail\":\"x\"}"));

    [Theory]
    [InlineData(401, "X-API-Key")]
    [InlineData(403, "Cloudflare Access")]
    [InlineData(404, "no such route")]
    public void HttpErrorHint_auth_and_route_codes_unchanged_on_exec(int status, string expect)
        => Assert.Contains(expect, OpsApiClient.HttpErrorHint(status, "/ops/exec", "whatever"));

    // ── The three signals that override "most often a nonzero exit" ──────────
    // Measured 2026-09-25: `echo hi; echo oops >&2; exit 3` returns 502 with body EXACTLY
    // "error code: 502", so the body cannot separate the two 502s — the command can.
    [Theory]
    [InlineData("cd /srv/app && scripts/query.sh x")]
    [InlineData("echo hi; echo oops >&2; exit 3")]
    [InlineData("echo rc=$?; false")]              // the echo is not LAST — still exits nonzero
    [InlineData(null)]
    public void HttpErrorHint_exec_cf_502_is_the_commands_exit_when_it_can_exit_nonzero(string? command)
    {
        var hint = OpsApiClient.HttpErrorHint(502, "/ops/exec", "error code: 502", command);
        Assert.Contains("EXITED NONZERO", hint);
        Assert.Contains("echo rc=$?", hint);
        Assert.DoesNotContain("never reached the host", hint);
    }

    [Theory]
    [InlineData("select 1 from ops.agent_dispatches where id > 150; echo rc=$?")]
    [InlineData("psql -c 'x'\necho \"rc=$?\"")]
    [InlineData("false || echo rc=$?")]
    [InlineData("grep -c nothing /etc/hosts || true")]
    public void HttpErrorHint_exec_cf_502_when_command_exits_zero_by_construction_is_the_edge(string command)
    {
        // Advising `; echo rc=$?` to a caller who already appended it was a loop.
        var hint = OpsApiClient.HttpErrorHint(502, "/ops/exec", "error code: 502", command);
        Assert.Contains("REJECTED AT CLOUDFLARE", hint);
        Assert.DoesNotContain("EXITED NONZERO", hint);
    }

    [Fact]
    public void HttpErrorHint_exec_502_with_cloudflare_html_page_is_the_edge_whatever_the_command()
    {
        const string page = "<!DOCTYPE html><html><head><title>Bad gateway | cloudflare</title>"
                          + "</head><body>Cloudflare Ray ID: 8c1f</body></html>";
        var hint = OpsApiClient.HttpErrorHint(502, "/ops/exec", page, "echo hi; exit 3");
        Assert.Contains("REJECTED AT CLOUDFLARE", hint);
    }

    // ── The two 502 shapes the SendAsync result must separate (2026-10-09) ──
    [Fact]
    public void OpsApiNonzeroExit_ops_api_json_reports_exit_and_keeps_output()
    {
        const string body = "{\"ok\":false,\"exit_code\":1,\"output\":\"Traceback (most recent call last):\\n"
                          + "ValueError: boom\"}";
        var r = OpsApiClient.OpsApiNonzeroExit(502, "/ops/exec", body);
        Assert.NotNull(r);
        Assert.StartsWith("EXIT 1", r);
        Assert.Contains("Traceback (most recent call last):\nValueError: boom", r);   // decoded, not escaped
        Assert.DoesNotContain("REJECTED AT CLOUDFLARE", r);
        Assert.DoesNotContain("ERROR (HTTP", r);
    }

    [Fact]
    public void OpsApiNonzeroExit_keeps_split_stdout_and_stderr()
    {
        const string body = "{\"ok\":false,\"exit_code\":3,\"stdout\":\"hi\",\"stderr\":\"oops\"}";
        var r = OpsApiClient.OpsApiNonzeroExit(502, "ops/exec", body)!;
        Assert.StartsWith("EXIT 3", r);
        Assert.Contains("[stdout]\nhi", r);
        Assert.Contains("[stderr]\noops", r);
    }

    [Fact]
    public void OpsApiNonzeroExit_timeout_and_empty_output()
    {
        var r = OpsApiClient.OpsApiNonzeroExit(502, "/ops/exec", "{\"ok\":false,\"exit_code\":124,\"output\":\"\"}")!;
        Assert.Contains("TIMEOUT", r);
        Assert.Contains("(no output)", r);
    }

    [Theory]
    [InlineData(502, "/ops/exec", "error code: 502")]   // CF's bare text page
    [InlineData(502, "/ops/exec", "<!DOCTYPE html><html><title>Bad gateway | cloudflare</title>Ray ID: 8c1f</html>")]
    [InlineData(502, "/ops/exec", "")]
    [InlineData(502, "/ops/logs/x", "{\"ok\":false,\"exit_code\":1,\"output\":\"x\"}")]   // not the exec route
    [InlineData(500, "/ops/exec", "{\"ok\":false,\"exit_code\":1,\"output\":\"x\"}")]
    public void OpsApiNonzeroExit_is_null_for_every_other_shape(int status, string path, string body)
        => Assert.Null(OpsApiClient.OpsApiNonzeroExit(status, path, body));

    [Fact]
    public void Genuine_cloudflare_html_502_on_exec_still_reads_as_the_edge_with_ray_id()
    {
        const string page = "<html><head><title>502 Bad gateway</title></head>"
                          + "<body>cf-ray: 8c1f2a3b4c5d-DFW</body></html>";
        Assert.Null(OpsApiClient.OpsApiNonzeroExit(502, "/ops/exec", page));
        var hint = OpsApiClient.HttpErrorHint(502, "/ops/exec", page, "python3 -c 'raise SystemExit(1)'");
        Assert.Contains("REJECTED AT CLOUDFLARE", hint);
        Assert.DoesNotContain("EXITED NONZERO", hint);
    }

    [Theory]
    [InlineData(1, "exited 1")]
    [InlineData(124, "TIMEOUT")]
    public void HttpErrorHint_exec_502_with_ops_api_json_names_the_exit_code(int code, string expect)
    {
        var hint = OpsApiClient.HttpErrorHint(
            502, "/ops/exec", $"{{\"ok\":false,\"exit_code\":{code},\"output\":\"hi\"}}", "x");
        Assert.Contains(expect, hint);
        Assert.DoesNotContain("CLOUDFLARE", hint);
    }

    [Fact]
    public void HttpErrorHint_403_access_login_page_still_points_at_the_service_token()
        => Assert.Contains("CF_ACCESS_CLIENT_ID",
            OpsApiClient.HttpErrorHint(403, "/ops/exec", "<html>Cloudflare Access sign in</html>", "ls"));

    [Fact]
    public void ExecCommandOf_reads_the_body_command_only_for_the_exec_route()
    {
        var body = new { command = "echo hi", timeout_seconds = 5 };
        Assert.Equal("echo hi", OpsApiClient.ExecCommandOf("/ops/exec", body));
        Assert.Null(OpsApiClient.ExecCommandOf("/ops/executor", body));
        Assert.Null(OpsApiClient.ExecCommandOf("/ops/deploy", body));
        Assert.Null(OpsApiClient.ExecCommandOf("/ops/exec", null));
    }
}
