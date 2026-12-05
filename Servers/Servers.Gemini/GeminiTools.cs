using System.ComponentModel;
using System.Reflection;
using System.Text.Json;
using ModelContextProtocol.Server;

namespace Mcp.Servers.Gemini;

/// <summary>
/// MCP tools backed by Google Gemini over Vertex AI (REST + Google Search grounding).
/// Lets Claude Code offload token-heavy/cheap work and, importantly, do CITED WEB SEARCH
/// for current info past its training cutoff.
///
/// Auth: an "agent platform" Vertex Express API key (AQ.*) in env var GEMINI_API_KEY.
/// Billing rides the user's GCP project, so grounded search works with no extra setup.
/// (Replaces the retired gemini CLI delegation — see GeminiVertex.)
/// </summary>
[McpServerToolType]
public sealed class GeminiTools
{
    private readonly GeminiVertex _vertex = new();

    [McpServerTool, Description(
        "Run a prompt against Google Gemini (Vertex AI). For offloading token-heavy or cheap " +
        "tasks (bulk classification, summarisation, drafting). Default model gemini-2.5-flash; " +
        "'pro' for harder reasoning. Set runCode=true to let Gemini execute sandboxed Python " +
        "server-side (verified math, quick data crunching). This is NOT web search — use " +
        "gemini_web_search for current info.")]
    public Task<string> GeminiQuery(
        [Description("Prompt text.")] string prompt,
        [Description("Model alias: 'flash' (default), 'flash-lite', 'pro', or a full id like 'gemini-2.5-pro'.")] string? model = null,
        [Description("Allow Gemini to write + run Python in Google's sandbox to compute the answer.")] bool runCode = false,
        CancellationToken ct = default)
        => _vertex.GenerateAsync(new GeminiRequest { Prompt = prompt, Model = model, CodeExecution = runCode }, ct);

    [McpServerTool, Description(
        "Search the web via Gemini grounded search (Google Search grounding on Vertex). Returns a " +
        "synthesised answer with cited sources appended. Use for current events, live prices, recent " +
        "news, or any fact past Claude's training cutoff.")]
    public Task<string> GeminiWebSearch(
        [Description("Search query / question.")] string query,
        [Description("Model alias. Default 'flash' (sufficient for most searches).")] string? model = null,
        CancellationToken ct = default)
        => _vertex.GenerateAsync(new GeminiRequest
        {
            Prompt = $"Search the web and answer this with current information; cite your sources: {query}",
            Model = model,
            GroundedSearch = true,
        }, ct);

    [McpServerTool, Description(
        "Analyse a local image (chart screenshot, UI capture, diagram) or PDF with Gemini vision. " +
        "Supports png/jpg/jpeg/webp/gif/pdf up to ~15MB. Use for chart reads, screenshot QA, " +
        "document/table extraction from images.")]
    public async Task<string> GeminiVision(
        [Description("Question or instruction about the file.")] string prompt,
        [Description("Absolute path to a local image or PDF.")] string filePath,
        [Description("Model alias. Default 'flash'; 'pro' for hard visual reasoning.")] string? model = null,
        CancellationToken ct = default)
    {
        if (!File.Exists(filePath)) return $"ERROR: file not found: {filePath}";
        var mime = GeminiVertex.GuessMime(filePath);
        if (mime is null) return "ERROR: unsupported file type — use png/jpg/jpeg/webp/gif/pdf.";
        var bytes = await File.ReadAllBytesAsync(filePath, ct).ConfigureAwait(false);
        if (bytes.Length > 15_000_000) return $"ERROR: file is {bytes.Length / 1_000_000}MB — Vertex inline limit is ~15MB.";
        return await _vertex.GenerateAsync(new GeminiRequest
        {
            Prompt = prompt,
            Model = model,
            Inline = (mime, Convert.ToBase64String(bytes)),
        }, ct).ConfigureAwait(false);
    }

    [McpServerTool, Description(
        "Extract structured JSON from text via Gemini with a server-side-enforced JSON schema " +
        "(Vertex responseSchema constrained decoding — the reply is guaranteed to match the shape). " +
        "Schema uses Vertex style: {\"type\":\"OBJECT\",\"properties\":{...},\"required\":[...]} with " +
        "STRING/NUMBER/BOOLEAN/ARRAY/OBJECT types.")]
    public async Task<string> GeminiExtract(
        [Description("The text/instruction to extract from.")] string prompt,
        [Description("Vertex-style JSON schema the reply must match.")] string jsonSchema,
        [Description("Model alias. Default 'flash'.")] string? model = null,
        CancellationToken ct = default)
    {
        try { using var _ = JsonDocument.Parse(jsonSchema); }
        catch (JsonException ex) { return $"ERROR: jsonSchema is not valid JSON: {ex.Message}"; }
        return await _vertex.GenerateAsync(new GeminiRequest
        {
            Prompt = prompt,
            Model = model,
            ResponseSchemaJson = jsonSchema,
        }, ct).ConfigureAwait(false);
    }

    [McpServerTool, Description(
        "Read one or more specific web pages with Gemini's urlContext tool and answer a question " +
        "about them, with a list of what was fetched appended. Use when you already KNOW the URL " +
        "(docs page, article, filing) — cheaper and more targeted than web search.")]
    // PARAMETERS RENAMED 2026-09-06: `urls` -> `url` and `question` -> `prompt`. The transcript
    // audit (mcp/scripts/tool-usage-audit.py) found callers passing `url` and `prompt` and being
    // rejected with a -32602, and they were right to: GeminiQuery next door takes `prompt` for
    // exactly this, so `question` was one idea under two names inside one server. `url` stays
    // singular because that is what a caller reaches for; the description carries the plural,
    // which is where a caller actually looks for it. A parameter name is an API surface, and a
    // mismatch here only ever shows up as somebody else's mistake.
    public Task<string> GeminiReadUrl(
        [Description("URL(s) to read, space-separated (up to ~5).")] string url,
        [Description("What to answer from the page content.")] string prompt,
        [Description("Model alias. Default 'flash'.")] string? model = null,
        CancellationToken ct = default)
        => _vertex.GenerateAsync(new GeminiRequest
        {
            Prompt = $"Read {url} and answer: {prompt}",
            Model = model,
            UrlContext = true,
        }, ct);

    [McpServerTool, Description(
        "Diagnostics for the Gemini Vertex backend (no real work). 'ping' = cheap live round-trip, " +
        "'config' = is the key set + backend ready, 'version' = build info.")]
    public async Task<string> GeminiInfo(
        [Description("Action: 'ping', 'config', 'version'.")] string action,
        CancellationToken ct = default)
        => action switch
        {
            "ping" => await _vertex.GenerateAsync("Reply with one word: pong", null, grounded: false, ct).ConfigureAwait(false),
            "config" => _vertex.Configured
                ? $"ok: Vertex API key set — grounded web search ready (default model {_vertex.DefaultModel})."
                : "NOT configured: set GEMINI_API_KEY (the agent-platform AQ.* key) in the MCP env.",
            // Include the DLL write-time so a stale deployed build is detectable at a glance
            // (the running gateway ships its own copy of this assembly — see scripts/health.ps1).
            "version" => $"Mcp.Servers.Gemini {Assembly.GetExecutingAssembly().GetName().Version} " +
                         $"built {File.GetLastWriteTimeUtc(Assembly.GetExecutingAssembly().Location):yyyy-MM-dd HH:mm}Z " +
                         $"— Vertex AI grounded backend (default model {_vertex.DefaultModel})",
            _ => $"Unknown action '{action}'. Valid: ping, config, version.",
        };
}
