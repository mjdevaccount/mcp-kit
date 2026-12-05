namespace Mcp.Servers.Gemini;

/// <summary>
/// One Vertex generateContent call. All capability toggles verified live on the
/// Vertex Express (AQ.*) key 2026-07-03: grounded search, urlContext, codeExecution,
/// responseSchema structured output, and inline image/PDF input all work.
/// </summary>
public sealed record GeminiRequest
{
    public required string Prompt { get; init; }

    /// <summary>Model alias/id; null → default (see GeminiVertex.ResolveModel).</summary>
    public string? Model { get; init; }

    /// <summary>Attach the googleSearch grounding tool (live web + citations).</summary>
    public bool GroundedSearch { get; init; }

    /// <summary>Attach the urlContext tool (fetch + read specific URLs named in the prompt).</summary>
    public bool UrlContext { get; init; }

    /// <summary>Attach the codeExecution tool (server-side sandboxed Python).</summary>
    public bool CodeExecution { get; init; }

    /// <summary>Raw JSON schema (Vertex OBJECT/STRING/NUMBER style). When set, the reply is
    /// constrained server-side to this shape via responseMimeType=application/json.</summary>
    public string? ResponseSchemaJson { get; init; }

    /// <summary>Inline file input (image or PDF), base64-encoded.</summary>
    public (string MimeType, string Base64)? Inline { get; init; }
}
