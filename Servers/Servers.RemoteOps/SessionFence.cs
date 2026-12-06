using System.Text.Json;

namespace Mcp.Servers.RemoteOps;

/// <summary>
/// The market-hours fence, client-side. It ASKS the control plane's own fence first
/// (<c>GET {Fence.Path}?tier=</c>), so this client and every caller on the host read one policy.
/// The consumer's static window (<see cref="FenceOptions"/>: days + open/close in a time zone) is
/// only the FALLBACK for when the host's fence cannot be asked or could not evaluate. It is
/// holiday-unaware on purpose: configured as the host fence's own blind superset, a fallback can
/// only refuse more, never allow a change into the session. The host's server-side fence still
/// stands; this check refuses BEFORE launching an async job whose failure would only surface on a
/// later status poll.
/// </summary>
public sealed class SessionFence
{
    private readonly FenceOptions _o;
    private readonly TimeZoneInfo _zone;
    private readonly int _open, _close;

    public SessionFence(FenceOptions options)
    {
        _o = options;
        _zone = TimeZoneInfo.FindSystemTimeZoneById(options.TimeZone);
        var open = TimeOnly.Parse(options.Open);
        var close = TimeOnly.Parse(options.Close);
        _open = open.Hour * 60 + open.Minute;
        _close = close.Hour * 60 + close.Minute;
    }

    public string Path => _o.Path;
    public string DeployTier => _o.DeployTier;
    public string UiTier => _o.UiTier;
    public string AdhocTier => _o.AdhocTier;

    /// <summary>The static window: start inclusive, end exclusive, on the configured days.</summary>
    public bool IsInFenceWindow(DateTimeOffset utcNow)
    {
        var local = TimeZoneInfo.ConvertTime(utcNow, _zone);
        if (!_o.Days.Contains(local.DayOfWeek)) return false;
        var minutes = local.Hour * 60 + local.Minute;
        return minutes >= _open && minutes < _close;
    }

    private string WindowText =>
        $"{string.Join("/", _o.Days.Select(d => d.ToString()[..3]))} {_o.Open}-{_o.Close} {_o.TimeZone}";

    /// <summary>The static fallback: the refusal when the window blocks this call; null when it may proceed. Pure.</summary>
    public string? Check(DateTimeOffset utcNow, string? emergency)
    {
        if (!IsInFenceWindow(utcNow)) return null;
        if (!string.IsNullOrWhiteSpace(emergency)) return null;
        var local = TimeZoneInfo.ConvertTime(utcNow, _zone);
        return $"REFUSED: market hours ({local:HH:mm} local, fallback window {WindowText}). " +
               "Changes inside the fenced session have caused live outages. If the site is down " +
               "and this truly cannot wait, retry with emergency=\"<reason>\" — the reason is " +
               "logged and pushed to the operator.";
    }

    /// <summary>
    /// Decide from the host's answer (<paramref name="fenceBody"/> = the fence route's response
    /// text, or an <c>ERROR ...</c> string from <see cref="OpsApiClient"/>). Pure.
    /// A fence that LOOKED (<c>ok:true</c> with a boolean <c>allowed</c>) is obeyed in both
    /// directions -- including an allow inside the static window (a holiday, a half-day
    /// afternoon, an unfenced tier). Anything else -- unreachable, a 404 from a control plane
    /// without the route, a blind fence, an unreadable body -- falls back to <see cref="Check"/>.
    /// An emergency reason crosses either refusal; the host logs and pushes it.
    /// </summary>
    public string? Decide(string? fenceBody, string tier, DateTimeOffset utcNow, string? emergency)
    {
        if (TryRead(fenceBody, out var allowed, out var reason, out var nextOk))
        {
            if (allowed || !string.IsNullOrWhiteSpace(emergency)) return null;
            return Fenced(tier, reason, nextOk);
        }
        var fallback = Check(utcNow, emergency);
        return fallback is null ? null
            : fallback + $" (The host's fence could not answer for tier '{tier}': {Short(fenceBody)} " +
              "— this is the holiday-blind static fallback, which only ever refuses more.)";
    }

    /// <summary>The refusal text for a fence that looked and is closed -- the client's own
    /// (<see cref="Decide"/>) and the host's (<see cref="FromServer"/>) say the same thing.</summary>
    internal static string Fenced(string tier, string reason, string? nextOk)
    {
        var when = nextOk is null ? string.Empty : $" Next allowed: {nextOk}.";
        return $"REFUSED: market hours — the host's market-hours fence is closed for tier " +
               $"'{tier}' ({reason}).{when} Changes inside the fenced session have caused live " +
               "outages. If the site is down and this truly cannot wait, retry with " +
               "emergency=\"<reason>\" — the reason is logged and pushed to the operator.";
    }

    /// <summary>
    /// The host's OWN refusal (its control plane's server-side fence) mapped to the refusal this
    /// client already speaks, or null for any other response. Pure.
    /// 423 <c>{fenced:true}</c> = inside the fence with no reason; 503 <c>{blind:true}</c> = the
    /// host could not determine the market state and failed closed. Matched on the control
    /// plane's JSON, so a Cloudflare 503 page (no <c>blind</c> field) keeps its own diagnosis.
    /// </summary>
    internal static string? FromServer(int status, string? body, string defaultTier)
    {
        if (status is not (423 or 503) || string.IsNullOrWhiteSpace(body) || body.TrimStart()[0] != '{')
            return null;
        try
        {
            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return null;
            string? Str(string k) => root.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.String
                ? v.GetString() : null;
            bool Flag(string k) => root.TryGetProperty(k, out var v) && v.ValueKind == JsonValueKind.True;
            var tier = Str("tier") ?? defaultTier;
            if (status == 423 && Flag("fenced"))
                return Fenced(tier, Str("reason") ?? "inside the session", Str("next_open_window"))
                       + " (Refused by the host itself: its control plane's server-side fence.)";
            if (status == 503 && Flag("blind"))
                return $"REFUSED: market state unknown — the host's market-hours fence could not " +
                       $"evaluate for tier '{tier}' and the control plane fails closed ({Short(Str("output"))}). " +
                       "If this truly cannot wait, retry with emergency=\"<reason>\" — the reason " +
                       "is logged and pushed to the operator.";
            return null;
        }
        catch (JsonException)
        {
            return null;
        }
    }

    /// <summary>True only for a fence that looked: a JSON object with <c>ok: true</c> and a
    /// boolean <c>allowed</c>. Out-params carry the decision's reason and next allowed instant.</summary>
    internal static bool TryRead(string? body, out bool allowed, out string reason, out string? nextOk)
    {
        allowed = false; reason = "no reason given"; nextOk = null;
        if (string.IsNullOrWhiteSpace(body) || body.TrimStart()[0] != '{') return false;
        try
        {
            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object) return false;
            if (!root.TryGetProperty("ok", out var ok) || ok.ValueKind != JsonValueKind.True) return false;
            if (!root.TryGetProperty("allowed", out var a) ||
                a.ValueKind is not (JsonValueKind.True or JsonValueKind.False)) return false;
            allowed = a.ValueKind == JsonValueKind.True;
            if (root.TryGetProperty("decision", out var d) && d.ValueKind == JsonValueKind.Object)
            {
                if (d.TryGetProperty("reason", out var r) && r.ValueKind == JsonValueKind.String)
                    reason = r.GetString() ?? reason;
                if (d.TryGetProperty("next_open_window", out var n) && n.ValueKind == JsonValueKind.String)
                    nextOk = n.GetString();
            }
            return true;
        }
        catch (JsonException)
        {
            return false;
        }
    }

    private static string Short(string? s)
    {
        var t = (s ?? "(no answer)").ReplaceLineEndings(" ").Trim();
        return t.Length <= 160 ? t : t[..160] + "…";
    }
}
