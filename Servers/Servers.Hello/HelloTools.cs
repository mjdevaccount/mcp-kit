using System.ComponentModel;
using ModelContextProtocol.Server;

namespace Mcp.Servers.Hello;

[McpServerToolType]
public static class HelloTools
{
    [McpServerTool, Description("Say hello to a named recipient.")]
    public static string Hello(
        [Description("Who to greet.")] string name)
        => $"Hello, {name}!";
}
