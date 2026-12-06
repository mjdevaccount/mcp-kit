using Microsoft.Extensions.Configuration;

namespace Mcp.Servers.RemoteOps;

/// <summary>The ops-api credentials for one request, plus where they came from (never a value).</summary>
internal sealed record OpsCredentials(string BaseUrl, string CfId, string CfSecret, string ApiKey, string Source);

/// <summary>
/// Resolves the ops-api credentials PER REQUEST from the token file — the source of truth — with the
/// process environment only as a fallback.
///
/// Why: credentials taken only from env are frozen into the server when its client spawns it, and
/// a desktop client that rewrites its config from an in-memory copy keeps respawning the server
/// with a pre-rotation secret -- every call 403s while the file on disk is already right. A
/// rotated file is picked up by the next call, with no restart and no copy to go stale.
///
/// The file is <c>KEY=value</c> lines, parsed by the INI configuration provider (no hand parser).
/// It is re-read only when its mtime or length changes. Each key prefers the file and falls back to
/// env, so a machine without the file (CI) behaves as before. An unreadable or malformed file falls
/// back to env too, and <see cref="OpsCredentials.Source"/> says so — the auth error text carries
/// it, so a 403 names which copy was used.
/// </summary>
internal sealed class OpsCredentialSource
{
    private readonly string? _path;
    private readonly EndpointOptions _o;
    private readonly Func<string, string?> _env;
    private readonly object _gate = new();
    private (DateTime Mtime, long Length)? _stamp;
    private IConfiguration? _file;
    private string? _fileProblem;

    /// <param name="path">The token file, or null for env only.</param>
    internal OpsCredentialSource(string? path, Func<string, string?> env, EndpointOptions options)
    {
        _path = path;
        _env = env;
        _o = options;
    }

    /// <summary>The production source: the file <see cref="EndpointOptions.TokenFileEnv"/> names
    /// (when set), else <see cref="EndpointOptions.TokenFile"/>, else env only.</summary>
    internal static OpsCredentialSource From(EndpointOptions o, Func<string, string?> env)
    {
        var p = string.IsNullOrWhiteSpace(o.TokenFileEnv) ? null : env(o.TokenFileEnv);
        return new OpsCredentialSource(string.IsNullOrWhiteSpace(p) ? o.TokenFile : p, env, o);
    }

    public OpsCredentials Resolve()
    {
        IConfiguration? file;
        string? problem;
        lock (_gate)
        {
            Refresh();
            file = _file;
            problem = _fileProblem;
        }

        var fromFile = 0;
        var fromEnv = 0;
        string Pick(string name, bool secret)
        {
            var f = file?[name];
            if (!string.IsNullOrWhiteSpace(f)) { if (secret) fromFile++; return f.Trim(); }
            var e = _env(name);
            if (!string.IsNullOrWhiteSpace(e)) { if (secret) fromEnv++; return e.Trim(); }
            return "";
        }

        var cfId = Pick(_o.CfIdEnv, secret: true);
        var cfSecret = Pick(_o.CfSecretEnv, secret: true);
        var apiKey = Pick(_o.ApiKeyEnv, secret: true);
        var baseUrl = Pick(_o.BaseUrlEnv, secret: false);
        if (baseUrl.Length == 0) baseUrl = _o.DefaultBaseUrl;

        var source = (fromFile, fromEnv) switch
        {
            (> 0, 0) => "token file",
            (0, > 0) => "env",
            (> 0, > 0) => "token file + env",
            _ => "nothing",
        };
        if (problem is not null) source += $" ({problem})";
        return new OpsCredentials(baseUrl.TrimEnd('/'), cfId, cfSecret, apiKey, source);
    }

    /// <summary>Caller holds the lock. Rebuilds the file layer when the stamp moved.</summary>
    private void Refresh()
    {
        if (string.IsNullOrWhiteSpace(_path)) { Clear("no token file configured"); return; }
        (DateTime, long)? stamp;
        try
        {
            var fi = new FileInfo(_path);
            stamp = fi.Exists ? (fi.LastWriteTimeUtc, fi.Length) : null;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            Clear($"token file unreadable: {ex.GetType().Name}");
            return;
        }
        if (stamp is null) { Clear($"no token file at {_path}"); return; }
        if (_file is not null && stamp == _stamp) return;
        try
        {
            _file = new ConfigurationBuilder()
                .AddIniFile(_path, optional: false, reloadOnChange: false)
                .Build();
            _stamp = stamp;
            _fileProblem = null;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or FormatException
                                   or InvalidDataException)
        {
            Clear($"token file unreadable: {ex.GetType().Name}");
        }
    }

    private void Clear(string problem)
    {
        _file = null;
        _stamp = null;
        _fileProblem = problem;
    }
}
