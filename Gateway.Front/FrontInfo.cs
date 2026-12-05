namespace Mcp.Gateway.Front;

/// <summary>
/// Identity of the front and the switch between its two roles.
///
/// One binary, two roles (2026-11-14). Whatever path a client launches -- Claude Code's
/// <c>Gateway/bin/live/&lt;build&gt;/Mcp.Gateway.dll</c> or Claude Desktop's fixed slot
/// <c>Gateway/bin/Release/net8.0</c> -- the process becomes the FRONT: it owns the session's
/// stdio and runs the build named by <c>Gateway/bin/live/current.txt</c> as a child with
/// <c>--serve</c>. So no client config changes, and Desktop (which rewrites its config from the
/// copy it loaded at startup) needs nothing new.
/// </summary>
public static class FrontInfo
{
    /// <summary>
    /// The front's code version. Bump it whenever the front's behaviour changes, together with
    /// FRONT-VERSION.txt beside this file (a unit test pins the two equal). A running front can
    /// swap its CHILD but never itself, so the census reports a front on an older version as
    /// <c>front_outdated</c> -- a quiet state that clears when that session ends.
    /// </summary>
    public const int Version = 3;

    /// <summary>The argument that makes a gateway process serve MCP itself (the child role).</summary>
    public const string ServeArg = "--serve";

    /// <summary>
    /// Escape hatch: <c>MCP_GATEWAY_FRONT=0</c> in a gateway's environment makes it serve
    /// directly, exactly as before the front existed.
    /// </summary>
    public const string DisableEnv = "MCP_GATEWAY_FRONT";

    public static bool IsServeMode(string[] args, Func<string, string?>? env = null)
    {
        env ??= Environment.GetEnvironmentVariable;
        return args.Contains(ServeArg, StringComparer.Ordinal) || env(DisableEnv) == "0";
    }

    /// <summary>
    /// The args the MCP host should see: <c>--serve</c> removed, because the host's command-line
    /// configuration provider would otherwise read it as a key wanting a value.
    /// </summary>
    public static string[] HostArgs(string[] args) => args.Where(a => a != ServeArg).ToArray();
}
