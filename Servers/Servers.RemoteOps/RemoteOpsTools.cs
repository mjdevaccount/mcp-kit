using System.ComponentModel;
using ModelContextProtocol.Server;

namespace Mcp.Servers.RemoteOps;

/// <summary>
/// Remote-management tools for one host, through its <c>ops-api</c> control plane (see
/// <see cref="OpsApiClient"/>). The real work (containers, deploys, modes) lives server-side;
/// these tools are thin, typed HTTP callers. Every name, URL, credential env var, gate and fence
/// tier is the consumer's (<see cref="RemoteOpsOptions"/>); the descriptions below are the
/// library's defaults, which a consumer may replace per tool and per parameter.
///
/// Two client-side guards run BEFORE any request leaves this process, both via
/// <see cref="GuardAsync"/>: the <see cref="MutateGate"/> (every state-changing tool is disarmed
/// unless an operator armed the consumer's gate env var) and the <see cref="SessionFence"/> (the
/// session-dangerous verbs ask the host's fence and refuse while it is closed for their tier
/// without an emergency reason; when the host cannot answer, the consumer's static window
/// decides). Read-only tools take neither -- they are what an incident needs.
///
/// Served names are <c>{prefix}_{snake_case(method)}</c> (<see cref="RemoteOpsHost.ServedName"/>).
/// </summary>
[McpServerToolType]
public sealed class RemoteOpsTools
{
    private readonly OpsApiClient _api;
    private readonly RemoteOpsHost? _host;
    private readonly RemoteOpsOptions _o;
    private readonly SessionFence _fence;
    private readonly bool _mutateAllowed;
    private readonly Func<DateTimeOffset> _clock;
    private readonly Func<string, CancellationToken, Task<string>> _askFence;

    /// <summary>What the offline test seam's fence answers: nothing, so the static fallback
    /// decides -- the same path a control plane without the route takes.</summary>
    internal const string NoFenceInTests = "ERROR: no host fence in this test (offline seam).";

    /// <summary>The trimmed reason to forward, or null for none: a blank reason is no reason, on
    /// the wire as in <see cref="SessionFence.Decide"/>.</summary>
    internal static string? ReasonOrNull(string? emergency)
        => string.IsNullOrWhiteSpace(emergency) ? null : emergency.Trim();

    /// <summary>Production: what <see cref="RemoteOpsHost.CreateTool"/> builds per call. Gate state
    /// is the host's once-read snapshot; the clock is the wall clock; the fence is the host's.</summary>
    internal RemoteOpsTools(RemoteOpsHost host)
        : this(host.Options, new OpsApiClient(host), host.MutateArmed, null, null) => _host = host;

    /// <summary>Test seam: inject the gate state, a pinned clock and the host fence's answer so the
    /// guards can be asserted without process-global environment variables or the network. With
    /// no <paramref name="askFence"/> the fence never answers and the static window decides.</summary>
    internal RemoteOpsTools(RemoteOpsOptions options, bool mutateAllowed, Func<DateTimeOffset>? clock = null,
                            Func<string, CancellationToken, Task<string>>? askFence = null)
        : this(options, new OpsApiClient("https://ops.example.invalid", "", "", ""), mutateAllowed, clock,
               askFence ?? ((_, _) => Task.FromResult(NoFenceInTests))) { }

    /// <summary>Test seam: inject the ops-api client too, so a tool call can be driven end to end
    /// through a real MCP server against a local listener. With no <paramref name="askFence"/> the
    /// fence is asked through that client.</summary>
    internal RemoteOpsTools(RemoteOpsOptions options, OpsApiClient api, bool mutateAllowed,
                            Func<DateTimeOffset>? clock = null,
                            Func<string, CancellationToken, Task<string>>? askFence = null)
    {
        _o = options;
        _fence = new SessionFence(options.Fence);
        _api = api;
        _mutateAllowed = mutateAllowed;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _askFence = askFence ?? ((tier, ct) =>
            _api.GetAsync(_fence.Path + OpsApiClient.Query(("tier", tier)), 20, ct));
    }

    private string Served(string method) => $"{_o.ToolPrefix}_{RemoteOpsHost.SdkName(method)}";

    /// <summary>
    /// The single choke point for both client-side guards. Order matters: the mutate gate is the
    /// standing policy and is checked first, so a closed gate reports the closed gate rather than
    /// a market-hours message the operator would "fix" with an emergency reason.
    /// </summary>
    /// <param name="tool">C# method name (must appear in <see cref="MutateGate.MutatingTools"/>);
    /// the refusal names its SERVED name.</param>
    /// <param name="fenceTier">The host fence's tier for this call, or null when the call is not
    /// session-sensitive. Per call because it is per-ACTION for <see cref="Service"/>.</param>
    /// <param name="emergency">Operator's reason to cross the fence; blank means refuse.</param>
    internal async Task<string?> GuardAsync(string tool, string? fenceTier, string? emergency,
                                            CancellationToken ct = default)
    {
        var closed = MutateGate.Check(_mutateAllowed, Served(tool), _o.MutateGateEnv, _o.HostLabel,
                                      MutateGate.ReadOnlyTools.Select(Served));
        if (closed is not null) return closed;
        if (fenceTier is null) return null;
        // Ask the host's fence; anything but a fence that looked falls back to the static window
        // inside SessionFence.Decide. The ask is a GET with no argument surface beyond the tier.
        var answer = await _askFence(fenceTier, ct).ConfigureAwait(false);
        return _fence.Decide(answer, fenceTier, _clock(), emergency);
    }

    [McpServerTool, Description(
        "At-a-glance health of the managed host: container summary, key endpoint codes and the " +
        "pipeline mode, as the control plane's GET /ops/health reports them. Call it first. No args.")]
    public Task<string> Health(CancellationToken ct = default)
        => _api.GetAsync("/ops/health", 60, ct);

    [McpServerTool, Description(
        "One-call root-cause snapshot from the control plane (GET /ops/diagnose): top-down, it " +
        "stops at the first broken layer. Broader than the health tool for an outage. No args.")]
    public Task<string> Diagnose(CancellationToken ct = default)
        // GET /ops/diagnose: a fixed read a server-side exec fence never refuses. The configured
        // legacy command over /ops/exec only for a control plane without the route.
        => OpsApiClient.WithFallbackAsync(
            "/ops/diagnose",
            c => _api.GetAsync("/ops/diagnose", 60, c),
            _o.Legacy.DiagnoseCommand is { } cmd
                ? c => _api.PostJsonAsync("/ops/exec", new { command = cmd, timeout_seconds = 45 }, 60, c)
                : null,
            ct);

    [McpServerTool, Description(
        "Start a zero-downtime deploy of a service on the host. ASYNC: returns a {deploy_id} " +
        "immediately; poll the deploy-status tool until 'success' or 'failed'. MUTATING: needs the " +
        "mutate gate armed, and asks the host's market-hours fence.")]
    public async Task<string> Deploy(
        [Description("Service to deploy. Default 'service'.")] string service = "service",
        [Description("Skip the image pull and deploy what is already local.")] bool noPull = false,
        [Description("Fence override: refused while the host fence is closed for the deploy tier unless this " +
            "gives the reason it cannot wait. Logged and pushed to the operator.")] string emergency = "",
        CancellationToken ct = default)
    {
        // Same fence as the host's deploy script, checked BEFORE launching the async job --
        // otherwise the refusal only surfaces on a later status poll.
        var refusal = await GuardAsync(nameof(Deploy), _fence.DeployTier, emergency, ct)
            .ConfigureAwait(false);
        if (refusal is not null) return refusal;
        return await _api.PostAsync(
            "/ops/deploy" + OpsApiClient.Query(
                ("service", string.IsNullOrWhiteSpace(service) ? "service" : service.Trim()),
                ("no_pull", noPull ? "true" : "false"),
                ("emergency", (emergency ?? string.Empty).Trim())),
            60, ct).ConfigureAwait(false);
    }

    /// <summary>
    /// A deploy_id is generated by the control plane as a timestamp plus the job kind. Anything
    /// outside this shape is not one, and must never reach a shell interpolation.
    /// </summary>
    internal static bool IsDeployId(string s)
        => System.Text.RegularExpressions.Regex.IsMatch(s, @"^[A-Za-z0-9._-]{1,120}$");

    /// <summary>
    /// The shell that reads one deploy job's status/meta/log out of <paramref name="jobsDir"/>
    /// (the legacy read). Separated out so a test can assert it never reaches for an HTTP route.
    /// </summary>
    internal static string BuildDeployStatusCommand(string jobsDir, string deployId, int logTail)
    {
        var tail = logTail <= 0 ? 4000 : logTail;
        return
            $"D={jobsDir}/{deployId}; " +
            "if [ ! -d \"$D\" ]; then echo \"ERROR: no such deploy job: " + deployId + "\"; " +
            "echo 'recent:'; ls -1t " + jobsDir + " 2>/dev/null | head -5; else " +
            "echo \"deploy_id: " + deployId + "\"; " +
            "echo \"status: $(cat \"$D/status\" 2>/dev/null || echo unknown)\"; " +
            "echo '--- meta ---'; cat \"$D/meta.json\" 2>/dev/null || echo '(not written yet — job still running)'; " +
            $"echo '--- log (last {tail} chars) ---'; tail -c {tail} \"$D/log\" 2>/dev/null; fi";
    }

    [McpServerTool, Description(
        "Poll a deploy (or rollback) by the deploy_id it returned: status ('running' | 'success' | " +
        "'failed'), health code, commits and a tail of the job log (GET /ops/jobs/{id}).")]
    public Task<string> DeployStatus(
        [Description("The deploy_id the deploy/rollback tool returned.")] string deployId,
        [Description("Max chars of the job log to include from the end. Default 4000.")] int logTail = 4000,
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(deployId))
            return Task.FromResult("ERROR: deployId must not be empty.");
        deployId = deployId.Trim();
        if (!IsDeployId(deployId))
            return Task.FromResult(
                "ERROR: deployId must look like an ops-api job id (letters, digits, '.', '_', '-').");

        // GET /ops/jobs/{id}, not /ops/deploy/status: a WAF in front of the control plane may
        // refuse the latter path while the host is healthy. The job files over /ops/exec stay as
        // the fallback for a control plane without the route, when the consumer configured them.
        var id = deployId;
        var tail = logTail <= 0 ? 4000 : logTail;
        return OpsApiClient.WithFallbackAsync(
            "/ops/jobs/{id}",
            c => _api.GetAsync(
                $"/ops/jobs/{OpsApiClient.Seg(id)}" + OpsApiClient.Query(("log_tail", tail.ToString())), 30, c),
            _o.Legacy.JobsDir is { } dir
                ? c => _api.PostJsonAsync(
                    "/ops/exec",
                    new { command = BuildDeployStatusCommand(dir, id, logTail), timeout_seconds = 30 },
                    45, c)
                : null,
            ct);
    }

    [McpServerTool, Description(
        "Recent deploy history on the host: the last N deploy/rollback jobs. Default 10.")]
    public Task<string> Deploys(
        [Description("How many recent deploys to list. Default 10.")] int limit = 10,
        CancellationToken ct = default)
        => _api.GetAsync(
            "/ops/deploys" + OpsApiClient.Query(("limit", (limit <= 0 ? 10 : limit).ToString())),
            30, ct);

    [McpServerTool, Description(
        "Rebuild and swap the static UI bundle behind the host's public site (POST /ops/ui-deploy). " +
        "ASYNC like deploy: poll the deploy-status tool with the returned deploy_id. MUTATING: needs " +
        "the mutate gate armed; asks the host fence on the UI tier.")]
    public async Task<string> UiDeploy(
        [Description("Fence override: refused while the host fence is closed for the UI tier unless this gives the " +
            "reason it cannot wait. Sent to the host, which logs it.")] string emergency = "",
        CancellationToken ct = default)
    {
        var refusal = await GuardAsync(nameof(UiDeploy), _fence.UiTier, emergency, ct)
            .ConfigureAwait(false);
        if (refusal is not null) return refusal;
        return await _api.PostAsync(
            "/ops/ui-deploy" + OpsApiClient.Query(("emergency", ReasonOrNull(emergency))), 60, ct)
            .ConfigureAwait(false);
    }

    [McpServerTool, Description(
        "Roll a service back to the previously-active color (flip only, no rebuild). ASYNC: poll the " +
        "deploy-status tool. MUTATING: needs the mutate gate armed. Deliberately NOT fenced -- this " +
        "is the break-glass recovery path.")]
    public async Task<string> Rollback(
        [Description("Service to roll back. Default 'service'.")] string service = "service",
        CancellationToken ct = default)
    {
        // Gated but NOT fenced, on purpose. Rollback is the recovery action for a deploy that went
        // bad; fencing it would block the fix while leaving the breakage in place.
        var refusal = await GuardAsync(nameof(Rollback), fenceTier: null, emergency: null, ct)
            .ConfigureAwait(false);
        if (refusal is not null) return refusal;
        return await _api.PostAsync(
            "/ops/rollback" + OpsApiClient.Query(
                ("service", string.IsNullOrWhiteSpace(service) ? "service" : service.Trim())),
            60, ct).ConfigureAwait(false);
    }

    [McpServerTool, Description(
        "The host watchdog snapshot (GET /ops/monitor): an overall verdict plus per-check detail, " +
        "with age_seconds and a 'stale' flag so a dead watchdog is obvious. No args.")]
    public Task<string> Monitor(CancellationToken ct = default)
        => _api.GetAsync("/ops/monitor", 30, ct);

    [McpServerTool, Description(
        "The host's network-evidence report (GET /ops/net-evidence): which link dropped, when. " +
        "READ-ONLY and never gated. No args.")]
    public Task<string> NetEvidence(CancellationToken ct = default)
        => _api.GetAsync("/ops/net-evidence", 45, ct);

    [McpServerTool, Description(
        "Pending OS/app updates per box in the fleet (GET /ops/fleet): a count only when the snapshot " +
        "is fresh, otherwise 'UNKNOWN' with why. READ-ONLY and never gated. No args.")]
    public Task<string> FleetUpdates(CancellationToken ct = default)
        => _api.GetAsync("/ops/fleet", 30, ct);

    [McpServerTool, Description(
        "Tail a service's container logs on the host (GET /ops/logs/{service}). Default 50 lines.")]
    public Task<string> Logs(
        [Description("Service or full container name.")] string service,
        [Description("Number of trailing log lines. Default 50.")] int lines = 50,
        CancellationToken ct = default)
        => _api.GetAsync(
            $"/ops/logs/{OpsApiClient.Seg(service)}" + OpsApiClient.Query(("lines", (lines <= 0 ? 50 : lines).ToString())),
            60, ct);

    [McpServerTool, Description(
        "start / stop / restart a single compose service on the host. Only those three actions. " +
        "MUTATING: needs the mutate gate armed; 'stop' and 'restart' are also fenced ('start' is " +
        "not -- it only ever brings things back).")]
    public async Task<string> Service(
        [Description("Action: 'start', 'stop', or 'restart'.")] string action,
        // NAMED `service`, NOT `name`: every neighbouring tool takes `service` for this concept,
        // and callers consistent with them were rejected with a -32602 validation error while it
        // was `name`. Two names for one idea inside one server is a defect that only shows up as
        // somebody else's mistake.
        [Description("Compose service name.")] string service,
        [Description("Fence override for stop/restart: refused while the host fence is closed unless this gives " +
            "the reason it cannot wait. Sent to the host, which logs it.")] string emergency = "",
        CancellationToken ct = default)
    {
        var err = ValidateServiceAction(action, service);
        if (err is not null) return err;
        var a = action.Trim().ToLowerInvariant();
        // 'start' is recovery -- never fence the way back up. stop/restart drop a live container.
        var refusal = await GuardAsync(nameof(Service),
            a is "stop" or "restart" ? _fence.AdhocTier : null, emergency, ct).ConfigureAwait(false);
        if (refusal is not null) return refusal;
        return await _api.PostAsync(
            // THE WIRE PARAMETER IS `name`: the control plane's contract, not ours. Only the tool
            // schema says `service`; changing this string would be a live 422.
            $"/ops/service/{a}" + OpsApiClient.Query(("name", service.Trim()), ("emergency", ReasonOrNull(emergency))),
            180, ct).ConfigureAwait(false);
    }

    [McpServerTool, Description(
        "Flip the host between 'live' and 'dormant' (POST /ops/mode/{state}). MUTATING: needs the " +
        "mutate gate armed, and fenced in BOTH directions.")]
    public async Task<string> Mode(
        [Description("Target state: 'live' or 'dormant'.")] string state,
        [Description("Fence override: refused while the host fence is closed unless this gives the reason it " +
            "cannot wait. Sent to the host, which logs it.")] string emergency = "",
        CancellationToken ct = default)
    {
        var normalized = (state ?? string.Empty).Trim().ToLowerInvariant();
        if (normalized is not ("live" or "dormant"))
            return $"ERROR: state must be 'live' or 'dormant', got '{state}'.";
        var refusal = await GuardAsync(nameof(Mode), _fence.AdhocTier, emergency, ct)
            .ConfigureAwait(false);
        if (refusal is not null) return refusal;
        return await _api.PostAsync(
            $"/ops/mode/{normalized}" + OpsApiClient.Query(("emergency", ReasonOrNull(emergency))), 180, ct)
            .ConfigureAwait(false);
    }

    // NOTE: there is deliberately NO restore tool. A database restore drops and rebuilds live
    // data, and a model-fillable confirm=true parameter is not a human gate. Run it on the host.

    [McpServerTool, Description(
        "Escape hatch: run an arbitrary command on the host and return its output (POST /ops/exec, " +
        "auth-gated and logged by the control plane). MUTATING and the most dangerous verb here: " +
        "needs the mutate gate armed AND is fenced. For read-only questions use the read tools.")]
    public async Task<string> Exec(
        [Description("Command to run on the host (a single shell command line).")] string command,
        [Description("Timeout in seconds. Default 120.")] int timeoutSeconds = 120,
        [Description("Fence override: refused while the host fence is closed unless this gives the reason it " +
            "cannot wait. Sent in the request body; the host logs it before the command runs.")] string emergency = "",
        CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(command))
            return "ERROR: command must not be empty.";
        var refusal = await GuardAsync(nameof(Exec), _fence.AdhocTier, emergency, ct)
            .ConfigureAwait(false);
        if (refusal is not null) return refusal;
        var t = timeoutSeconds <= 0 ? 120 : timeoutSeconds;
        // BODY, not the query string. A shell command has no length bound, and a tunnel rejects
        // an over-long URL before it reaches the control plane -- on exactly the long commands an
        // incident calls for. A URL is also logged in full by every hop. `emergency` rides in the
        // body beside the command (null when blank).
        return await _api.PostJsonAsync(
            "/ops/exec", new { command, timeout_seconds = t, emergency = ReasonOrNull(emergency) }, t + 15, ct)
            .ConfigureAwait(false);
    }

    // ----- pure validators (unit-tested; no IO) -----

    internal static readonly string[] AllowedActions = { "start", "stop", "restart" };

    /// <summary>Returns an error string if the action/name is invalid; null if OK.</summary>
    internal static string? ValidateServiceAction(string action, string name)
    {
        var a = (action ?? string.Empty).Trim().ToLowerInvariant();
        if (Array.IndexOf(AllowedActions, a) < 0)
            return $"ERROR: action must be one of start/stop/restart, got '{action}'.";
        if (string.IsNullOrWhiteSpace(name))
            return "ERROR: service name must not be empty.";
        return null;
    }
}
