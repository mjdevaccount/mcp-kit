using System.Net;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;

[assembly: InternalsVisibleTo("Mcp.Servers.Gemini.Tests")]

namespace Mcp.Servers.Gemini;

/// <summary>
/// HTTP client to Google Vertex AI (<c>aiplatform.googleapis.com</c>) using an
/// "agent platform" Express API key (<c>x-goog-api-key</c>, the <c>AQ.*</c> format).
///
/// Replaces the retired <c>gemini</c> CLI path — Google shut the Gemini CLI for the
/// AI Pro/Ultra consumer tiers on 2026-06-18, and the Antigravity CLI (`agy`) that
/// replaced it can't be driven headlessly (non-TTY stdout drop + agent-loop quota
/// lockouts). Vertex with the Express key works directly over REST, web search is the
/// native <c>googleSearch</c> grounding tool, and billing rides the user's already-billed
/// GCP project — so grounded search works with no extra setup.
///
/// Env:
///   GEMINI_API_KEY        the AQ.* Vertex Express key (required)
///   GEMINI_DEFAULT_MODEL  default model id (optional; default gemini-2.5-flash)
///   GEMINI_VERTEX_BASE    publishers/models base URL (optional; sensible default)
/// </summary>
public sealed class GeminiVertex
{
    /// <summary>Known-good model on Vertex Express; last-resort retry target when an alias 404s.</summary>
    internal const string FallbackModel = "gemini-2.5-flash";

    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(180) };

    private readonly string _apiKey;
    private readonly string _baseUrl;
    private readonly string _defaultModel;

    public GeminiVertex()
    {
        _apiKey = Environment.GetEnvironmentVariable("GEMINI_API_KEY")
               ?? Environment.GetEnvironmentVariable("VERTEX_API_KEY")
               ?? string.Empty;
        _baseUrl = (Environment.GetEnvironmentVariable("GEMINI_VERTEX_BASE")
                 ?? "https://aiplatform.googleapis.com/v1/publishers/google/models").TrimEnd('/');
        // gemini-2.5-flash is confirmed available on Vertex Express for the agent-platform key;
        // the *-latest aliases (AI-Studio names) 404 on this endpoint.
        _defaultModel = Environment.GetEnvironmentVariable("GEMINI_DEFAULT_MODEL") ?? FallbackModel;
    }

    public bool Configured => !string.IsNullOrWhiteSpace(_apiKey);

    /// <summary>The model id used when the caller passes no/'flash'/'auto' alias.</summary>
    public string DefaultModel => _defaultModel;

    internal string ResolveModel(string? model) => (model?.Trim().ToLowerInvariant()) switch
    {
        null or "" or "flash" or "auto" => _defaultModel,
        "flash-lite" => "gemini-2.5-flash-lite",
        "pro" => "gemini-2.5-pro",
        _ => model!.Trim(),
    };

    /// <summary>Back-compat convenience: plain or grounded one-shot generate.</summary>
    public Task<string> GenerateAsync(string prompt, string? model, bool grounded, CancellationToken ct)
        => GenerateAsync(new GeminiRequest { Prompt = prompt, Model = model, GroundedSearch = grounded }, ct);

    /// <summary>One-shot generateContent with any combination of capabilities (see GeminiRequest).
    /// Model-alias rot guard: Google renames/retires model ids (the *-latest AI-Studio aliases 404 on
    /// Vertex Express). If the resolved model 404s, retry once on the known-good fallback instead of
    /// surfacing a dead tool — flagged in the reply so the operator can fix the alias.</summary>
    public async Task<string> GenerateAsync(GeminiRequest req, CancellationToken ct)
    {
        if (!Configured)
            return "ERROR: no Vertex API key. Set GEMINI_API_KEY (the agent-platform AQ.* key) in the MCP env.";

        var resolved = ResolveModel(req.Model);
        var body = BuildBody(req);
        var (status, text) = await SendOnceAsync(resolved, body, ct).ConfigureAwait(false);
        if (status == HttpStatusCode.NotFound && !string.Equals(resolved, FallbackModel, StringComparison.OrdinalIgnoreCase))
        {
            var (retryStatus, retryText) = await SendOnceAsync(FallbackModel, body, ct).ConfigureAwait(false);
            if (retryStatus == HttpStatusCode.OK)
                return $"(note: model '{resolved}' 404s on Vertex Express — answered with {FallbackModel}; fix the alias/env)\n{retryText}";
        }
        return text;
    }

    /// <summary>Vertex generateContent request body. Internal for tests.</summary>
    internal static Dictionary<string, object?> BuildBody(GeminiRequest req)
    {
        var parts = new List<object>();
        if (req.Inline is { } inl)
            parts.Add(new { inlineData = new { mimeType = inl.MimeType, data = inl.Base64 } });
        parts.Add(new { text = req.Prompt });

        var body = new Dictionary<string, object?>
        {
            ["contents"] = new[] { new { role = "user", parts = parts.ToArray() } },
        };

        var tools = new List<object>();
        if (req.GroundedSearch) tools.Add(new { googleSearch = new { } });
        if (req.UrlContext) tools.Add(new { urlContext = new { } });
        if (req.CodeExecution) tools.Add(new { codeExecution = new { } });
        if (tools.Count > 0) body["tools"] = tools.ToArray();

        if (!string.IsNullOrWhiteSpace(req.ResponseSchemaJson))
            body["generationConfig"] = new Dictionary<string, object?>
            {
                ["responseMimeType"] = "application/json",
                ["responseSchema"] = JsonSerializer.Deserialize<JsonElement>(req.ResponseSchemaJson),
            };
        return body;
    }

    /// <summary>image/PDF mime from a file extension; null = unsupported. Internal for tests.</summary>
    internal static string? GuessMime(string path) => Path.GetExtension(path).ToLowerInvariant() switch
    {
        ".png" => "image/png",
        ".jpg" or ".jpeg" => "image/jpeg",
        ".webp" => "image/webp",
        ".gif" => "image/gif",
        ".pdf" => "application/pdf",
        _ => null,
    };

    private async Task<(HttpStatusCode Status, string Text)> SendOnceAsync(string modelId, Dictionary<string, object?> body, CancellationToken ct)
    {
        var url = $"{_baseUrl}/{modelId}:generateContent";

        using var msg = new HttpRequestMessage(HttpMethod.Post, url);
        msg.Headers.Add("x-goog-api-key", _apiKey);
        msg.Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json");

        try
        {
            using var resp = await Http.SendAsync(msg, ct).ConfigureAwait(false);
            var json = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            return resp.IsSuccessStatusCode
                ? (resp.StatusCode, ParseAnswer(json))
                : (resp.StatusCode, $"gemini/vertex {(int)resp.StatusCode}: {Truncate(ExtractError(json), 600)}");
        }
        catch (Exception ex)
        {
            return ((HttpStatusCode)0, $"gemini/vertex request failed: {ex.Message}");
        }
    }

    private static string ParseAnswer(string json)
    {
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        if (!root.TryGetProperty("candidates", out var cands) || cands.GetArrayLength() == 0)
            return "(no answer returned)";

        var cand = cands[0];
        var sb = new StringBuilder();
        if (cand.TryGetProperty("content", out var content) && content.TryGetProperty("parts", out var parts))
            foreach (var p in parts.EnumerateArray())
                if (p.TryGetProperty("text", out var t))
                    sb.Append(t.GetString());

        // Citations from Google Search grounding, when present.
        if (cand.TryGetProperty("groundingMetadata", out var gm)
            && gm.TryGetProperty("groundingChunks", out var chunks) && chunks.GetArrayLength() > 0)
        {
            sb.Append("\n\nSources:");
            var i = 1;
            foreach (var c in chunks.EnumerateArray())
            {
                if (!c.TryGetProperty("web", out var web)) continue;
                var uri = web.TryGetProperty("uri", out var u) ? u.GetString() : null;
                if (string.IsNullOrWhiteSpace(uri)) continue;
                var title = web.TryGetProperty("title", out var ti) ? ti.GetString() : uri;
                sb.Append($"\n[{i++}] {title} — {uri}");
            }
        }

        // urlContext tool: list what was actually fetched (and whether it succeeded).
        if (cand.TryGetProperty("urlContextMetadata", out var ucm)
            && ucm.TryGetProperty("urlMetadata", out var urls) && urls.GetArrayLength() > 0)
        {
            sb.Append("\n\nRead:");
            foreach (var u in urls.EnumerateArray())
            {
                var uri = u.TryGetProperty("retrievedUrl", out var ru) ? ru.GetString() : null;
                if (string.IsNullOrWhiteSpace(uri)) continue;
                var st = u.TryGetProperty("urlRetrievalStatus", out var s) ? s.GetString() : null;
                sb.Append($"\n- {uri}{(string.IsNullOrEmpty(st) ? "" : $" ({st})")}");
            }
        }

        var outp = sb.ToString().Trim();
        return outp.Length == 0 ? "(empty response)" : outp;
    }

    private static string ExtractError(string json)
    {
        try
        {
            using var d = JsonDocument.Parse(json);
            if (d.RootElement.TryGetProperty("error", out var e) && e.TryGetProperty("message", out var m))
                return m.GetString() ?? json;
        }
        catch { /* fall through to raw */ }
        return json;
    }

    private static string Truncate(string s, int n) => s.Length <= n ? s : s[..n] + "…";
}
