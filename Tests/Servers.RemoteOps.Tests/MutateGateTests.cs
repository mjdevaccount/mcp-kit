namespace Mcp.Servers.RemoteOps.Tests;

using System.Reflection;
using Mcp.Servers.RemoteOps;
using ModelContextProtocol.Server;

/// <summary>
/// The client-side guards: the mutate gate and the market-hours fence extended to every
/// session-dangerous verb.
///
/// Every test here is offline. The mutating tools are exercised through the internal
/// <c>RemoteOpsTools(bool, Func&lt;DateTimeOffset&gt;)</c> seam with the gate CLOSED or the clock
/// pinned inside the fence window, so each call returns its refusal synchronously and no HTTP is
/// attempted — which is also what proves each tool actually routes through <c>Guard</c>. No test
/// mutates a process-global environment variable (audit mcp-020).
/// </summary>
public class MutateGateTests
{
    // Mon 2026-07-06 12:00 ET (EDT, UTC-4) — squarely inside the 09:15-16:35 fence.
    private static readonly DateTimeOffset InWindow = new(2026, 7, 6, 16, 0, 0, TimeSpan.Zero);
    // Mon 2026-07-06 22:00 ET — outside it.
    private static readonly DateTimeOffset OutOfWindow = new(2026, 7, 7, 2, 0, 0, TimeSpan.Zero);

    // ── IsOpen: what arms the gate ───────────────────────────────────────────
    [Theory]
    [InlineData("1")]
    [InlineData("true")]
    [InlineData("TRUE")]
    [InlineData("yes")]
    [InlineData("on")]
    [InlineData("  1  ")]
    public void IsOpen_accepts_the_affirmative_values(string value)
        => Assert.True(MutateGate.IsOpen(value));

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("0")]
    [InlineData("false")]
    [InlineData("no")]
    [InlineData("off")]
    [InlineData("maybe")]
    public void IsOpen_is_closed_by_default_and_for_anything_else(string? value)
        => Assert.False(MutateGate.IsOpen(value));

    // ── Check: the refusal has to be actionable ──────────────────────────────
    [Fact]
    public void Check_returns_null_when_open()
        => Assert.Null(MutateGate.Check(gateOpen: true, nameof(RemoteOpsTools.Exec), TestOptions.Gate, "the test host", MutateGate.ReadOnlyTools));

    [Fact]
    public void Check_refusal_names_the_tool_the_variable_and_the_read_only_alternatives()
    {
        var msg = MutateGate.Check(gateOpen: false, nameof(RemoteOpsTools.Exec), TestOptions.Gate, "the test host", MutateGate.ReadOnlyTools);
        Assert.NotNull(msg);
        Assert.Contains("REFUSED", msg);
        Assert.Contains("Exec", msg);
        Assert.Contains(TestOptions.Gate, msg);
        Assert.Contains(nameof(RemoteOpsTools.Health), msg);   // an escape route that still works
    }

    // ── Guard: ordering + the two axes ───────────────────────────────────────
    [Fact]
    public async Task Guard_reports_the_closed_gate_before_the_fence_and_never_asks_the_box()
    {
        // Both would refuse. The gate must win, or the operator "fixes" the market-hours message
        // with an emergency reason and gets a second, different refusal. A closed gate also sends
        // nothing over the wire — not even the fence question.
        var asked = 0;
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: false, clock: () => InWindow,
            askFence: (_, _) => { asked++; return Task.FromResult(Refused); });
        var msg = await tools.GuardAsync(nameof(RemoteOpsTools.Deploy), TestOptions.Fence.DeployTier, emergency: "", ct: TestContext.Current.CancellationToken);
        Assert.NotNull(msg);
        Assert.Contains(TestOptions.Gate, msg);
        Assert.DoesNotContain("market hours", msg);
        Assert.Equal(0, asked);
    }

    [Fact]
    public async Task Guard_applies_the_fallback_fence_once_the_gate_is_open()
    {
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => InWindow);
        var msg = await tools.GuardAsync(nameof(RemoteOpsTools.Exec), TestOptions.Fence.AdhocTier, emergency: "", ct: TestContext.Current.CancellationToken);
        Assert.NotNull(msg);
        Assert.Contains("market hours", msg);
        Assert.Contains("could not answer", msg);   // the offline seam: the static window decided
    }

    [Fact]
    public async Task Guard_lets_an_emergency_reason_cross_the_fence()
    {
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => InWindow,
            askFence: (_, _) => Task.FromResult(Refused));
        Assert.Null(await tools.GuardAsync(nameof(RemoteOpsTools.Exec), TestOptions.Fence.AdhocTier, emergency: "site down", ct: TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task Guard_does_not_fence_the_non_sensitive_verbs_even_mid_session()
    {
        // Rollback and Service('start') are recovery paths — gated, never fenced.
        var asked = 0;
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => InWindow,
            askFence: (_, _) => { asked++; return Task.FromResult(Refused); });
        Assert.Null(await tools.GuardAsync(nameof(RemoteOpsTools.Rollback), fenceTier: null, emergency: null, ct: TestContext.Current.CancellationToken));
        Assert.Equal(0, asked);
    }

    [Fact]
    public async Task Guard_allows_everything_when_open_and_out_of_window_with_no_box_answer()
    {
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => OutOfWindow);
        Assert.Null(await tools.GuardAsync(nameof(RemoteOpsTools.Deploy), TestOptions.Fence.DeployTier, emergency: "", ct: TestContext.Current.CancellationToken));
    }

    // ── the host's fence is obeyed in BOTH directions ─────────────────────────
    private const string Allowed =
        """{"ok":true,"allowed":true,"exit_code":0,"decision":{"allowed":true,"reason":"exchange closed (holiday)","source":"db","tier":"service"}}""";
    private const string Refused =
        """{"ok":true,"allowed":false,"exit_code":1,"decision":{"allowed":false,"reason":"inside the session window","next_open_window":"2026-07-06T20:35:00Z","source":"db","tier":"service"}}""";

    [Fact]
    public async Task A_box_allow_inside_the_weekday_window_is_obeyed()
    {
        // A holiday / half-day afternoon / unfenced tier: the static window would refuse, the host
        // knows better. This is the reason the client asks.
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => InWindow,
            askFence: (_, _) => Task.FromResult(Allowed));
        Assert.Null(await tools.GuardAsync(nameof(RemoteOpsTools.Deploy), TestOptions.Fence.DeployTier, emergency: "", ct: TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task A_box_refusal_outside_the_weekday_window_is_obeyed()
    {
        // The other direction: the host refuses where the static window would allow (a policy
        // blackout, a pad change). The client must not override the host with its own twin.
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => OutOfWindow,
            askFence: (_, _) => Task.FromResult(Refused));
        var msg = await tools.GuardAsync(nameof(RemoteOpsTools.Deploy), TestOptions.Fence.DeployTier, emergency: "", ct: TestContext.Current.CancellationToken);
        Assert.NotNull(msg);
        Assert.Contains("REFUSED: market hours", msg);
        Assert.Contains("inside the session window", msg);
        Assert.Contains("2026-07-06T20:35:00Z", msg);
    }

    [Theory]
    [InlineData("service", "service")]
    [InlineData(" Some-Service ", "service")]
    [InlineData("", "service")]
    [InlineData("something-new", "service")]   // an unknown service is the fenced default
    public async Task Deploy_asks_the_tier_its_service_belongs_to(string service, string tier)
    {
        string? askedTier = null;
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => InWindow,
            askFence: (t, _) => { askedTier = t; return Task.FromResult(Refused); });
        var result = await tools.Deploy(service: service, ct: TestContext.Current.CancellationToken);
        Assert.Contains("REFUSED: market hours", result);
        Assert.Equal(tier, askedTier);
    }

    public static TheoryData<string, Func<RemoteOpsTools, Task<string>>> TierOfEachFencedVerb => new()
    {
        { "ui",    t => t.UiDeploy() },
        { "adhoc", t => t.Service("stop", "worker") },
        { "adhoc", t => t.Service("restart", "worker") },
        { "adhoc", t => t.Mode("live") },
        { "adhoc", t => t.Exec("uptime") },
    };

    [Theory]
    [MemberData(nameof(TierOfEachFencedVerb))]
    public async Task Each_fenced_verb_asks_its_policy_tier(string tier, Func<RemoteOpsTools, Task<string>> call)
    {
        string? askedTier = null;
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => InWindow,
            askFence: (t, _) => { askedTier = t; return Task.FromResult(Refused); });
        Assert.Contains("REFUSED: market hours", await call(tools));
        Assert.Equal(tier, askedTier);
    }

    // ── every mutating tool actually routes through the gate ─────────────────
    // A guard you forget to call is the failure mode; these calls would hit the network if the
    // guard were missing, so a missing guard shows up as a hang/HTTP error, not a silent pass.

    public static TheoryData<string, Func<RemoteOpsTools, Task<string>>> MutatingCalls => new()
    {
        { nameof(RemoteOpsTools.Deploy),   t => t.Deploy() },
        { nameof(RemoteOpsTools.UiDeploy), t => t.UiDeploy() },
        { nameof(RemoteOpsTools.Rollback), t => t.Rollback() },
        { nameof(RemoteOpsTools.Service),  t => t.Service("restart", "service") },
        { nameof(RemoteOpsTools.Mode),     t => t.Mode("dormant") },
        { nameof(RemoteOpsTools.Exec),     t => t.Exec("uptime") },
    };

    [Theory]
    [MemberData(nameof(MutatingCalls))]
    public async Task Every_mutating_tool_refuses_with_the_gate_closed(
        string tool, Func<RemoteOpsTools, Task<string>> call)
    {
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: false, clock: () => OutOfWindow);
        var result = await call(tools);
        Assert.Contains("REFUSED (mutate gate closed)", result);
        Assert.Contains(TestOptions.Served(tool), result);
    }

    // ── the session-fenced subset, with the gate open ────────────────────────
    public static TheoryData<Func<RemoteOpsTools, Task<string>>> SessionFencedCalls => new()
    {
        t => t.Deploy(),
        t => t.UiDeploy(),
        t => t.Service("stop", "worker"),
        t => t.Service("restart", "worker"),
        t => t.Mode("dormant"),
        t => t.Mode("live"),
        t => t.Exec("docker compose down"),
    };

    [Theory]
    [MemberData(nameof(SessionFencedCalls))]
    public async Task Every_session_dangerous_verb_refuses_mid_session_without_a_reason(
        Func<RemoteOpsTools, Task<string>> call)
    {
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: true, clock: () => InWindow);
        var result = await call(tools);
        Assert.Contains("REFUSED: market hours", result);
    }

    [Fact]
    public async Task Argument_validation_still_runs_before_the_guards()
    {
        // A bad action should read as a bad action, not as a policy refusal.
        var tools = new RemoteOpsTools(TestOptions.Value, mutateAllowed: false, clock: () => InWindow);
        Assert.Contains("action must be one of", await tools.Service("kill", "service", ct: TestContext.Current.CancellationToken));
        Assert.Contains("state must be 'live' or 'dormant'", await tools.Mode("sideways", ct: TestContext.Current.CancellationToken));
        Assert.Contains("command must not be empty", await tools.Exec("   ", ct: TestContext.Current.CancellationToken));
    }

    // ── classification is exhaustive (the drift guard) ───────────────────────
    [Fact]
    public void Every_tool_on_RemoteOpsTools_is_classified_read_only_or_mutating()
    {
        // The point of keeping the two lists as data: a NEW tool that nobody classified fails here
        // rather than shipping ungated. A per-callsite session-sensitive flag inside OpsApiClient could
        // not do this — an unflagged call is indistinguishable from a deliberately-unflagged one.
        var declared = typeof(RemoteOpsTools)
            .GetMethods(BindingFlags.Public | BindingFlags.Instance)
            .Where(m => m.GetCustomAttribute<McpServerToolAttribute>() is not null)
            .Select(m => m.Name)
            .ToArray();

        Assert.NotEmpty(declared);
        var classified = MutateGate.ReadOnlyTools.Concat(MutateGate.MutatingTools).ToArray();

        var unclassified = declared.Except(classified).ToArray();
        Assert.True(unclassified.Length == 0,
            "Unclassified remote-ops tool(s): " + string.Join(", ", unclassified) +
            ". Add each to MutateGate.ReadOnlyTools or MutateGate.MutatingTools (and wire Guard()).");

        var stale = classified.Except(declared).ToArray();
        Assert.True(stale.Length == 0,
            "MutateGate lists a tool that no longer exists: " + string.Join(", ", stale));

        Assert.Empty(MutateGate.ReadOnlyTools.Intersect(MutateGate.MutatingTools));
    }
}
