namespace Mcp.Servers.RemoteOps.Tests;

using System.Reflection;

/// <summary>
/// The exec payload travels in the BODY, never the URL.
///
/// MEASURED 2026-08-17. <c>command</c> was a query parameter, so the whole shell command rode in
/// the URL. The long diagnostic commands came back 502 and never appeared in the box's ops-api
/// journal at all, while every request that did arrive returned 200 — the tunnel was rejecting
/// them upstream on URL length. The escape hatch failed precisely when an incident made it worth
/// reaching for.
///
/// The quieter half: a URL is logged in full by every hop. An endpoint that runs arbitrary shell
/// is the last place to bend the rule that sensitive data never goes in a query string.
///
/// Asserted on the SOURCE of the two call sites because the alternative is a live HTTP round
/// trip against the tunnel, and the thing that can silently regress here is which overload a
/// future edit reaches for — not the serialisation, which the runtime already guarantees.
/// </summary>
public class ExecPayloadTests
{
    private static string ToolsSource()
    {
        // Walk up from the test binary to the repo root, so this works from `dotnet test` in CI
        // and from a worktree checkout without hardcoding either layout.
        var dir = new DirectoryInfo(Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location)!);
        while (dir is not null && !Directory.Exists(Path.Combine(dir.FullName, "Servers")))
            dir = dir.Parent;
        Assert.NotNull(dir);
        var path = Path.Combine(dir!.FullName, "Servers", "Servers.RemoteOps", "RemoteOpsTools.cs");
        Assert.True(File.Exists(path), $"could not find RemoteOpsTools.cs from {dir.FullName}");
        return File.ReadAllText(path);
    }

    [Fact]
    public void No_exec_call_site_builds_the_command_into_a_query_string()
    {
        var src = ToolsSource();
        foreach (var line in src.Split('\n'))
        {
            if (!line.Contains("/ops/exec")) continue;
            Assert.DoesNotContain("Query(", line);
        }
    }

    [Fact]
    public void The_command_is_never_a_query_tuple_anywhere()
    {
        // Catches the multi-line form the check above would step over: `Query(` on its own line
        // with `("command", ...)` beneath it, which is exactly how Diagnose used to read.
        Assert.DoesNotContain("(\"command\",", ToolsSource());
    }

    [Fact]
    public void Every_exec_call_site_posts_a_json_body()
    {
        // Was a hardcoded "exactly 2". That made adding a legitimate third exec caller
        // (DeployStatus, which reads the deploy job files because the WAF refuses the
        // /ops/deploy/status route) look like a ratchet breach, which invites editing the number
        // instead of checking the property. The property is what matters: EVERY exec call site
        // sends its payload in the body. Asserted structurally so it holds at any count.
        var lines = ToolsSource().Split('\n');
        var sites = 0;
        for (var i = 0; i < lines.Length; i++)
        {
            if (!lines[i].Contains("\"/ops/exec\"")) continue;
            sites++;
            // The call reads `_api.PostJsonAsync(` then `"/ops/exec",` on the next line; allow a
            // little slack for formatting without letting a GetAsync/PostAsync sneak past.
            var window = string.Join("\n", lines.Skip(Math.Max(0, i - 3)).Take(4));
            Assert.True(window.Contains("PostJsonAsync"),
                $"the /ops/exec call at line {i + 1} does not post a JSON body:\n{window}");
        }
        Assert.True(sites >= 3, $"expected at least 3 /ops/exec call sites, found {sites}");
    }

    [Fact]
    public void The_client_exposes_a_json_body_post()
    {
        var m = typeof(OpsApiClient).GetMethod("PostJsonAsync");
        Assert.NotNull(m);
        // (path, body, timeoutSeconds, ct) — the body must be a real parameter, not baked into
        // the path by the caller, or every call site is free to go back to string building.
        Assert.Equal("body", m!.GetParameters()[1].Name);
    }
}
