using System.Runtime.CompilerServices;
using ModelContextProtocol;

[assembly: InternalsVisibleTo("Mcp.Servers.RemoteOps.Tests")]

namespace Mcp.Servers.RemoteOps;

/// <summary>
/// HTTP client for an <c>ops-api</c>-shaped control plane behind Cloudflare Access: a public
/// hostname reached through a tunnel. Public HTTPS rather than a LAN transport on purpose: an MCP
/// server hosted inside a packaged desktop client's sandbox may be allowed the internet and denied
/// the private LAN, and a LAN connection then dies silently.
///
/// Two auth headers on every request: the Cloudflare Access service token
/// (<c>CF-Access-Client-Id</c>/<c>CF-Access-Client-Secret</c>, enforced at the CF edge) and the app
/// <c>X-API-Key</c> (checked by the control plane). Both are REQUIRED: a missing one used to be
/// skipped silently, which turned a config mistake into a Cloudflare login page parsed as an API
/// response. <see cref="ValidateAuthConfig"/> refuses before the request. Config is read per
/// request from the token file (<see cref="OpsCredentialSource"/>), each key falling back to the
/// same-named env var; the NAMES are the consumer's (<see cref="EndpointOptions"/>).
/// Transport/timeout/most non-2xx come back as an "ERROR ..." string the caller can read. The
/// exception is an AUTH failure -- the <see cref="ValidateAuthConfig"/> refusal and an HTTP 401/403 --
/// which throws <see cref="McpException"/>, so the SDK answers the call with <c>isError: true</c>:
/// a stale secret answered as ordinary tool text scores as a success in any audit keyed on
/// isError, and nothing pages. A credential failure is never a result.
/// </summary>
public sealed class OpsApiClient
{
    // One shared HttpClient (per gateway process) — the recommended pattern (no socket exhaustion).
    // Timeout is infinite ON PURPOSE: HttpClient's default 100s Timeout applies to SendAsync
    // independently of the per-call linked CTS below, so any call with timeoutSeconds > ~100
    // (Service/Mode 180, a long Exec) would be killed at 100s while the error message
    // reported the REQUESTED timeout. The per-call CancelAfter CTS is the only deadline.
    private static readonly HttpClient _http = new() { Timeout = Timeout.InfiniteTimeSpan };

    /// <summary>Test seam: the shared client's Timeout (must stay infinite — see the comment above).</summary>
    internal static TimeSpan SharedClientTimeout => _http.Timeout;

    // Resolved per request (OpsCredentialSource): a rotated token file is used by the next call,
    // and a stale copy frozen into the spawn env can no longer win over it.
    private readonly Func<OpsCredentials> _creds;
    private readonly EndpointOptions _names;
    private readonly string _remedy;
    private readonly string _adhocTier;

    public string BaseUrl => _creds().BaseUrl;

    /// <summary>The production client of a configured host.</summary>
    internal OpsApiClient(RemoteOpsHost host)
        : this(host.Credentials.Resolve, host.Options.Endpoint, host.Options.CredentialRemedy,
               host.Options.Fence.AdhocTier) { }

    internal OpsApiClient(Func<OpsCredentials> creds, EndpointOptions names, string remedy, string adhocTier)
    {
        _creds = creds;
        _names = names;
        _remedy = remedy;
        _adhocTier = adhocTier;
    }

    /// <summary>Test seam: explicit config, no token file, no process environment, default env names.</summary>
    internal OpsApiClient(string baseUrl, string cfId, string cfSecret, string apiKey)
        : this(() => new OpsCredentials(baseUrl.TrimEnd('/'), cfId, cfSecret, apiKey, "test"),
               new EndpointOptions(), "Re-place the credentials, then restart the client.", "adhoc") { }

    public Task<string> GetAsync(string path, int timeoutSeconds, CancellationToken ct = default)
        => SendAsync(HttpMethod.Get, path, timeoutSeconds, ct);

    public Task<string> PostAsync(string path, int timeoutSeconds, CancellationToken ct = default)
        => SendAsync(HttpMethod.Post, path, timeoutSeconds, ct);

    /// <summary>
    /// POST with a JSON body. Use this for anything whose size is not bounded by a short enum or
    /// id — above all <c>/ops/exec</c>, whose payload is a shell command.
    /// </summary>
    /// <remarks>
    /// The command used to ride in the query string. Measured 2026-08-17: the long diagnostic
    /// commands came back 502 and never reached the ops-api journal at all, because the tunnel
    /// rejects an over-long URL before it arrives — so the escape hatch failed exactly when an
    /// incident made it worth using. A URL is also logged in full by every hop, which is the one
    /// rule that must not bend for an endpoint that runs arbitrary shell.
    /// </remarks>
    public Task<string> PostJsonAsync(string path, object body, int timeoutSeconds,
                                      CancellationToken ct = default)
        => SendAsync(HttpMethod.Post, path, timeoutSeconds, ct, body);

    /// <summary>
    /// Pure: the error string when the auth config cannot produce both layers, or null when it can.
    /// Names every missing variable at once — resolving these one 403 at a time is the failure mode
    /// this replaces. Never echoes a value.
    /// </summary>
    internal static string? ValidateAuthConfig(string cfId, string cfSecret, string apiKey,
                                               EndpointOptions names, string remedy)
    {
        var missing = new List<string>();
        if (string.IsNullOrWhiteSpace(cfId)) missing.Add(names.CfIdEnv);
        if (string.IsNullOrWhiteSpace(cfSecret)) missing.Add(names.CfSecretEnv);
        if (string.IsNullOrWhiteSpace(apiKey)) missing.Add(names.ApiKeyEnv);
        if (missing.Count == 0) return null;
        var file = string.IsNullOrWhiteSpace(names.TokenFile) ? "" : $" The values live in {names.TokenFile}.";
        return "ERROR: ops-api auth not configured — missing " + string.Join(", ", missing) +
               ". Both layers are required: the Cloudflare Access service token gets past the CF " +
               "edge, the X-API-Key gets past the ops-api. Without the CF pair the request is " +
               "answered by a Cloudflare login page, not the API." + file + " " + remedy;
    }

    private async Task<string> SendAsync(HttpMethod method, string path, int timeoutSeconds,
                                        CancellationToken ct, object? jsonBody = null)
    {
        // Refuse before the request rather than sending one that cannot succeed. Silently omitting
        // a header made a missing service token look like an ops-api problem (audit mcp-007).
        var c = _creds();
        var misconfigured = ValidateAuthConfig(c.CfId, c.CfSecret, c.ApiKey, _names, _remedy);
        if (misconfigured is not null) throw new McpException($"{misconfigured} Credentials resolved from: {c.Source}.");

        var url = $"{c.BaseUrl}/{path.TrimStart('/')}";
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        cts.CancelAfter(TimeSpan.FromSeconds(timeoutSeconds <= 0 ? 120 : timeoutSeconds));
        try
        {
            using var req = new HttpRequestMessage(method, url);
            if (jsonBody is not null)
            {
                req.Content = new StringContent(
                    System.Text.Json.JsonSerializer.Serialize(jsonBody),
                    System.Text.Encoding.UTF8, "application/json");
            }
            req.Headers.Add("CF-Access-Client-Id", c.CfId);
            req.Headers.Add("CF-Access-Client-Secret", c.CfSecret);
            req.Headers.Add("X-API-Key", c.ApiKey);

            using var resp = await _http.SendAsync(req, cts.Token).ConfigureAwait(false);
            var body = await resp.Content.ReadAsStringAsync(cts.Token).ConfigureAwait(false);
            if (!resp.IsSuccessStatusCode)
            {
                var auth = AuthFailure((int)resp.StatusCode, method.Method, path, body, _names, _remedy);
                if (auth is not null)
                {
                    var text = $"{auth} Credentials resolved from: {c.Source}.";
                    // A 401/403 Cloudflare's own edge wrote (bare "error code: 10xx", WAF rule or
                    // client-signature ban) judged the URL, not the token: a distinct type so a
                    // read with an /ops/exec fallback can route around it. Still a tool error anywhere else.
                    if (IsCloudflareEdgeError(body)) throw new EdgeRejectedException(text);
                    throw new McpException(text);
                }
                var boxFence = SessionFence.FromServer((int)resp.StatusCode, body, _adhocTier);
                if (boxFence is not null) return boxFence;
                var nonzero = OpsApiNonzeroExit((int)resp.StatusCode, path, body);
                if (nonzero is not null) return nonzero;
                var hint = HttpErrorHint((int)resp.StatusCode, path, body, ExecCommandOf(path, jsonBody), _names);
                return $"ERROR (HTTP {(int)resp.StatusCode}){hint}: {(string.IsNullOrWhiteSpace(body) ? resp.ReasonPhrase : body)}";
            }
            return string.IsNullOrWhiteSpace(body) ? "(no output)" : body;
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return $"ERROR: ops-api request timed out after {timeoutSeconds}s ({method.Method} {path}).";
        }
        catch (Exception ex) when (ex is not McpException)
        {
            return $"ERROR: ops-api request failed ({ex.Message}). Check the tunnel + CF service-token config.";
        }
    }

    /// <summary>
    /// The tool-error text for an HTTP 401/403, or null for any other status. Pure, unit-tested.
    /// A Cloudflare Access 403 page is ~20-40KB of CSS and script around a few useful fields; it is
    /// cut to the Ray ID (what CF's logs key on) and the App AUD (which Access application refused
    /// — a mismatch there means the wrong app, not a wrong secret). Any other body is capped, so a
    /// refusal can never flood the context the way the 10-20 one did.
    /// </summary>
    internal static string? AuthFailure(int status, string method, string path, string? body,
                                        EndpointOptions? names = null, string? remedy = null)
    {
        if (status is not (401 or 403)) return null;
        // Cloudflare's own bare "error code: 10xx" (1010 = banned client signature, 1020 = WAF
        // rule) judges the CLIENT, not the token: still a tool error, but re-placing creds won't
        // fix it.
        if (IsCloudflareEdgeError(body))
            return $"ERROR (HTTP {status}) — REJECTED AT CLOUDFLARE ({body!.Trim()}): "
                   + $"{method} {path.Split('?')[0]}. Not a credential failure — a WAF rule or "
                   + "client-signature ban (1010/1020) refused the request before Access judged "
                   + "the service token.";
        var hint = HttpErrorHint(status, path, body, null, names);
        string detail;
        if (IsCloudflareHtmlPage(body))
        {
            var ray = CloudflareInfoValue(body, "Ray ID");
            var aud = CloudflareInfoValue(body, "App AUD");
            detail = $"Cloudflare Access page (Ray ID {ray ?? "absent"}, App AUD {aud ?? "absent"}; "
                     + $"{body!.Length} bytes of HTML dropped)";
        }
        else
        {
            var b = (body ?? string.Empty).Trim();
            detail = b.Length == 0 ? "(empty body)"
                   : b.Length <= AuthBodyCap ? b
                   : b[..AuthBodyCap] + $"... ({b.Length} bytes)";
        }
        return $"ERROR (HTTP {status}){hint}: {method} {path.Split('?')[0]} — {detail}. A credential "
               + "failure, not an outage: " + (remedy ?? "re-place the credentials, then restart the client.");
    }

    internal const int AuthBodyCap = 300;

    /// <summary>The value beside a label in a Cloudflare error page's info grid
    /// (<c>info-label</c>/<c>info-value</c> div pair), or null when the page has no such row.
    /// A regex, not an HTML parser: the grid is a fixed two-div shape and one field pair does
    /// not earn a dependency (AngleSharp considered).</summary>
    internal static string? CloudflareInfoValue(string? body, string label)
    {
        if (body is null) return null;
        var m = System.Text.RegularExpressions.Regex.Match(body,
            @"class=""info-label"">\s*" + System.Text.RegularExpressions.Regex.Escape(label)
            + @":?\s*</div>\s*<div class=""info-value"">\s*([^<]*?)\s*</div>",
            System.Text.RegularExpressions.RegexOptions.IgnoreCase);
        return m.Success && m.Groups[1].Value.Length > 0 ? m.Groups[1].Value : null;
    }

    /// <summary>
    /// Pure query-string builder — URL-escapes each value and omits null/empty params. Returns
    /// "?a=b&amp;c=d" or "" (no params). Unit-tested; keeps the tools free of manual escaping.
    /// </summary>
    internal static string Query(params (string key, string? val)[] parts)
    {
        var kept = parts
            .Where(p => !string.IsNullOrEmpty(p.val))
            .Select(p => $"{Uri.EscapeDataString(p.key)}={Uri.EscapeDataString(p.val!)}");
        var q = string.Join("&", kept);
        return q.Length > 0 ? "?" + q : "";
    }

    /// <summary>Escape a single path segment (e.g. a service name in /ops/logs/{svc}).</summary>
    internal static string Seg(string? s) => Uri.EscapeDataString((s ?? string.Empty).Trim());

    /// <summary>
    /// The diagnosis appended to a non-2xx ops-api response. Pure, unit-tested.
    ///
    /// A Cloudflare-generated error never reached the box: its body is CF's own short
    /// "error code: NNN" page rather than anything ops-api wrote. Reporting a WAF block as
    /// "ops-api may be down" cost a full outage investigation on 2026-08-23 against a healthy box
    /// (/ops/deploy/status is refused by the WAF on the path), so the hint says which side refused.
    ///
    /// /ops/exec is the exception to that reading. ops-api answers a command that RAN but exited
    /// nonzero with a 502 (its exec handler), and Cloudflare swaps that
    /// body for its own page — so the same "error code: 502" on the exec route most often means
    /// "your command failed, its output was discarded", not a WAF block. Seen live 2026-09-25: a
    /// bad <c>cd</c> and a trailing <c>grep -c</c> matching nothing both came back as the WAF
    /// text while <c>date</c> succeeded. The old advice, "verify with any exec call", was
    /// self-contradictory there — exec was the failing tool.
    ///
    /// "Most often" is not "always", and the body cannot tell (measured 2026-09-25: `echo hi;
    /// echo oops &gt;&amp;2; exit 3` returns exactly "error code: 502"). Three signals CAN, and
    /// win over the default, strongest first:
    ///   1. ops-api's own JSON with <c>exit_code</c> — ops-api spoke; name the code (124 = its timeout).
    ///   2. a Cloudflare HTML 5xx page (Ray ID) — authored by CF, never a rewrite of ops-api's JSON.
    ///   3. the <paramref name="command"/> exits 0 BY CONSTRUCTION (last statement `echo … $?`, or
    ///      `|| true`) — then ops-api cannot have 502'd it, so the edge did. Without this the hint
    ///      told a caller who had ALREADY appended `; echo rc=$?` to append `; echo rc=$?` — the
    ///      09-20 raw-SQL rejection's exact shape.
    /// </summary>
    internal static string HttpErrorHint(int status, string path, string? body, string? command = null,
                                         EndpointOptions? names = null)
    {
        names ??= new EndpointOptions();
        var cfEdge = IsCloudflareEdgeError(body) || IsCloudflareHtmlPage(body);
        var isExec = IsExecRoute(path);
        var exit = isExec ? OpsApiExitCode(body) : null;
        return status switch
        {
            401 => $" — ops-api rejected the X-API-Key (check {names.ApiKeyEnv})",
            403 => $" — Cloudflare Access blocked it (check {names.CfIdEnv}/{names.CfSecretEnv})",
            404 => " — no such route on the ops-api",
            502 when exit is not null =>
                $" — your command ran and exited {exit} (ops-api's own answer; its output follows)"
                + (exit == 124 ? " — 124 is ops-api's TIMEOUT code, raise timeoutSeconds" : ""),
            502 when isExec && !IsCloudflareHtmlPage(body) && !ExitsZeroByConstruction(command) =>
                " — on /ops/exec a 502 most often means THE COMMAND RAN AND EXITED NONZERO: "
                + "ops-api answers any nonzero exit with 502 and Cloudflare replaces the body, so "
                + "the output was discarded. Re-run with `; echo rc=$?` (or `|| true`) appended "
                + "to see the output and exit code. Only if a "
                + "trivial command like `date` ALSO fails is it the tunnel or a WAF rule.",
            502 or 503 or 504 when cfEdge =>
                " — " + EdgeRejected + ", the request never reached the host. "
                + "This is a WAF rule on the URL or payload, NOT an outage — verify with a "
                + "trivial exec call (`date`), which will still work. Route around it (read "
                + "the file over /ops/exec) rather than retrying.",
            502 or 503 or 504 => " — bad gateway (the tunnel or ops-api may be down)",
            _ => "",
        };
    }

    internal const string EdgeRejected = "REJECTED AT CLOUDFLARE";

    /// <summary>
    /// A dedicated read route first; its /ops/exec equivalent only when the route cannot answer:
    /// an ops-api older than the route (FastAPI's own 404 <c>{"detail":"Not Found"}</c> — the new
    /// routes never 404: a missing job is a 400) or a Cloudflare edge rejection of the URL (the
    /// WAF refused GET /ops/deploy/status/* for its whole life, so a new path is not assumed to
    /// pass). Client and server therefore land in either order. A fallback is SAID, never silent:
    /// a client still on it long after the server shipped means the route never reached the box.
    /// The edge rejection arrives two ways: a 50x reply carrying <see cref="EdgeRejected"/>, or a
    /// WAF 403 "error code: 1020", which <see cref="SendAsync"/> throws as
    /// <see cref="EdgeRejectedException"/> (a credential 401/403 still throws, never falls back).
    /// </summary>
    internal static async Task<string> WithFallbackAsync(
        string route, Func<CancellationToken, Task<string>> primary,
        Func<CancellationToken, Task<string>>? viaExec, CancellationToken ct)
    {
        // No legacy read configured (LegacyOptions): the route's own answer, whatever it is.
        if (viaExec is null) return await primary(ct).ConfigureAwait(false);
        string r;
        try
        {
            r = await primary(ct).ConfigureAwait(false);
        }
        catch (EdgeRejectedException)
        {
            return $"NOTE: {route} was rejected at the Cloudflare edge (403, a WAF rule) — read via /ops/exec instead.\n"
                   + await viaExec(ct).ConfigureAwait(false);
        }
        if (!NeedsExecFallback(r)) return r;
        var why = r.StartsWith("ERROR (HTTP 404)", StringComparison.Ordinal)
            ? $"this ops-api has no {route} (older than the route)"
            : $"{route} was rejected at the Cloudflare edge";
        return $"NOTE: {why} — read via /ops/exec instead.\n"
               + await viaExec(ct).ConfigureAwait(false);
    }

    /// <summary>Does this reply mean the dedicated route could not answer at all? Pure.</summary>
    internal static bool NeedsExecFallback(string? reply)
    {
        if (string.IsNullOrEmpty(reply)) return false;
        if (reply.StartsWith("ERROR (HTTP 404)", StringComparison.Ordinal))
            return reply.TrimEnd().EndsWith("{\"detail\":\"Not Found\"}", StringComparison.Ordinal);
        return reply.StartsWith("ERROR (HTTP 50", StringComparison.Ordinal)
               && reply.Contains(EdgeRejected, StringComparison.Ordinal);
    }

    private static bool IsExecRoute(string? path)
        => string.Equals((path ?? string.Empty).Split('?')[0].Trim('/'), "ops/exec",
                         StringComparison.OrdinalIgnoreCase);

    /// <summary>The shell command of an /ops/exec JSON body, or null for any other call.</summary>
    internal static string? ExecCommandOf(string path, object? jsonBody)
    {
        if (jsonBody is null || !IsExecRoute(path)) return null;
        try
        {
            using var doc = System.Text.Json.JsonDocument.Parse(System.Text.Json.JsonSerializer.Serialize(jsonBody));
            return doc.RootElement.TryGetProperty("command", out var c)
                   && c.ValueKind == System.Text.Json.JsonValueKind.String ? c.GetString() : null;
        }
        catch (Exception) { return null; }
    }

    /// <summary>
    /// Does the command's LAST statement guarantee exit 0 — `echo … $?`, or `… || true`? Then
    /// ops-api cannot have answered 502 for a nonzero exit.
    /// </summary>
    internal static bool ExitsZeroByConstruction(string? command)
    {
        if (string.IsNullOrWhiteSpace(command)) return false;
        var c = command.TrimEnd();
        return System.Text.RegularExpressions.Regex.IsMatch(c, @"(^|[;\n&|])\s*echo\b[^;&|\n]*\$\?[^;&|\n]*$")
            || System.Text.RegularExpressions.Regex.IsMatch(c, @"\|\|\s*(true|:)\s*$");
    }

    /// <summary>
    /// An /ops/exec 502 whose body is ops-api's OWN JSON is not a transport error: the command
    /// ran, exited N, and its output is right there. Rendered as "EXIT N" plus the decoded output
    /// (and stdout/stderr, should ops-api ever split them) instead of "ERROR (HTTP 502)" over a
    /// JSON-escaped blob. Null for every other response — those keep <see cref="HttpErrorHint"/>.
    /// 2026-10-09: a raising `python3 -c` read as "REJECTED AT CLOUDFLARE"; that was a
    /// Gateway DLL built 09-05, before #160/#161 taught the hint this shape (scripts/health.ps1
    /// [2/3] names a stale build).
    /// </summary>
    internal static string? OpsApiNonzeroExit(int status, string path, string? body)
    {
        if (status != 502 || !IsExecRoute(path)) return null;
        var exit = OpsApiExitCode(body);
        if (exit is null) return null;
        var sb = new System.Text.StringBuilder();
        sb.Append($"EXIT {exit} — the command ran on the host and exited nonzero (ops-api's own "
                  + "answer, HTTP 502; NOT the tunnel or a Cloudflare WAF rule)");
        if (exit == 124) sb.Append(" — 124 is ops-api's TIMEOUT code, raise timeoutSeconds");
        sb.Append('\n');
        using var doc = System.Text.Json.JsonDocument.Parse(body!);
        var printed = false;
        foreach (var key in new[] { "output", "stdout", "stderr" })
        {
            if (!doc.RootElement.TryGetProperty(key, out var v)
                || v.ValueKind != System.Text.Json.JsonValueKind.String) continue;
            var text = v.GetString();
            if (string.IsNullOrEmpty(text)) continue;
            sb.Append(key == "output" ? text : $"[{key}]\n{text}").Append('\n');
            printed = true;
        }
        if (!printed) sb.Append("(no output)\n");
        return sb.ToString().TrimEnd('\n');
    }

    /// <summary>ops-api's own <c>{ok:false, exit_code:N}</c> body → N; null for anything else.</summary>
    internal static int? OpsApiExitCode(string? body)
    {
        if (string.IsNullOrWhiteSpace(body) || !body.TrimStart().StartsWith('{')) return null;
        try
        {
            using var doc = System.Text.Json.JsonDocument.Parse(body);
            return doc.RootElement.ValueKind == System.Text.Json.JsonValueKind.Object
                   && doc.RootElement.TryGetProperty("exit_code", out var e)
                   && e.TryGetInt32(out var n) ? n : null;
        }
        catch (System.Text.Json.JsonException) { return null; }
    }

    /// <summary>
    /// A Cloudflare-authored HTML error page (carries a Ray ID). ops-api never emits HTML. Only
    /// consulted on 5xx: a 403 Access login page is Cloudflare HTML too and keeps its own hint.
    /// </summary>
    internal static bool IsCloudflareHtmlPage(string? body)
        => body is not null
           && body.Contains("<html", StringComparison.OrdinalIgnoreCase)
           && (body.Contains("cloudflare", StringComparison.OrdinalIgnoreCase)
               || body.Contains("cf-ray", StringComparison.OrdinalIgnoreCase)
               || body.Contains("Ray ID", StringComparison.OrdinalIgnoreCase));

    /// <summary>
    /// Did Cloudflare generate this error itself, meaning the request never reached the host?
    /// CF's own 5xx page is the bare text "error code: NNN"; anything ops-api emits is JSON or a
    /// stack. This is the ONLY signal separating a WAF rejection from a genuine outage — both
    /// arrive as a 502 — and conflating them sent a session hunting a downed tunnel on a healthy
    /// box for the whole life of the deploy-status route.
    /// </summary>
    internal static bool IsCloudflareEdgeError(string? body)
        => body is not null
           && System.Text.RegularExpressions.Regex.IsMatch(body, @"^\s*error code:\s*\d+\s*$");
}

/// <summary>A 401/403 written by Cloudflare's edge itself (WAF rule or client-signature ban), not
/// by Access judging the token. An <see cref="McpException"/> like any auth failure, so every caller
/// that does not catch it still gets a tool error; <see cref="OpsApiClient.WithFallbackAsync"/>
/// catches it and reads over /ops/exec instead.</summary>
internal sealed class EdgeRejectedException(string message) : McpException(message);
