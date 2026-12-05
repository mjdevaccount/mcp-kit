namespace Mcp.Servers.Gemini.Tests;

using System.Text.Json;
using Mcp.Servers.Gemini;

/// <summary>
/// Pins the generateContent body shapes for the capability toggles (all verified live on
/// Vertex Express 2026-07-03): tool attachment, responseSchema constrained decoding, and
/// inline image/PDF part ordering.
/// </summary>
public class GeminiRequestBodyTests
{
    private static string Body(GeminiRequest req) => JsonSerializer.Serialize(GeminiVertex.BuildBody(req));

    [Fact]
    public void Plain_prompt_has_no_tools_and_no_generation_config()
    {
        var json = Body(new GeminiRequest { Prompt = "hi" });
        Assert.Contains("\"text\":\"hi\"", json);
        Assert.DoesNotContain("tools", json);
        Assert.DoesNotContain("generationConfig", json);
    }

    [Theory]
    [InlineData(true, false, false, "googleSearch")]
    [InlineData(false, true, false, "urlContext")]
    [InlineData(false, false, true, "codeExecution")]
    public void Each_capability_attaches_its_tool(bool search, bool url, bool code, string expected)
    {
        var json = Body(new GeminiRequest { Prompt = "q", GroundedSearch = search, UrlContext = url, CodeExecution = code });
        Assert.Contains(expected, json);
    }

    [Fact]
    public void Capabilities_compose_into_one_tools_array()
    {
        var json = Body(new GeminiRequest { Prompt = "q", GroundedSearch = true, CodeExecution = true });
        Assert.Contains("googleSearch", json);
        Assert.Contains("codeExecution", json);
    }

    [Fact]
    public void Schema_sets_constrained_json_generation_config()
    {
        var schema = "{\"type\":\"OBJECT\",\"properties\":{\"x\":{\"type\":\"NUMBER\"}}}";
        var json = Body(new GeminiRequest { Prompt = "q", ResponseSchemaJson = schema });
        Assert.Contains("\"responseMimeType\":\"application/json\"", json);
        Assert.Contains("\"responseSchema\"", json);
        Assert.Contains("\"NUMBER\"", json);
    }

    [Fact]
    public void Inline_file_part_precedes_the_text_part()
    {
        var json = Body(new GeminiRequest { Prompt = "what is this", Inline = ("image/png", "QUJD") });
        var inlineIdx = json.IndexOf("inlineData", StringComparison.Ordinal);
        var textIdx = json.IndexOf("\"text\"", StringComparison.Ordinal);
        Assert.True(inlineIdx >= 0 && textIdx > inlineIdx, "inlineData must come before the text part");
        Assert.Contains("\"mimeType\":\"image/png\"", json);
    }

    [Theory]
    [InlineData("chart.png", "image/png")]
    [InlineData("shot.JPG", "image/jpeg")]
    [InlineData("doc.jpeg", "image/jpeg")]
    [InlineData("anim.webp", "image/webp")]
    [InlineData("x.gif", "image/gif")]
    [InlineData("filing.pdf", "application/pdf")]
    public void Mime_detection_by_extension(string path, string expected)
        => Assert.Equal(expected, GeminiVertex.GuessMime(path));

    [Theory]
    [InlineData("notes.txt")]
    [InlineData("data.csv")]
    [InlineData("noext")]
    public void Unsupported_extensions_return_null(string path)
        => Assert.Null(GeminiVertex.GuessMime(path));
}
