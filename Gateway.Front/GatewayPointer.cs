namespace Mcp.Gateway.Front;

/// <summary>
/// One reading of <c>Gateway/bin/live/current.txt</c>, the registered build register.ps1 writes
/// AFTER the build succeeds. The STAMP is content AND write time: register.ps1 rewrites the file on
/// every run, so a re-run on the same commit (a credential rotation, no code change) still moves
/// the stamp and every front re-spawns its child with the re-read env.
/// </summary>
public sealed record PointerReading(string? Dll, DateTime WrittenUtc, string? Error)
{
    public string Stamp => $"{WrittenUtc:O}|{Dll}";
}

public sealed class GatewayPointer
{
    /// <summary>Overrides where current.txt is looked for (tests, unusual layouts).</summary>
    public const string PathEnv = "MCP_GATEWAY_CURRENT";

    public string? PointerPath { get; }

    public GatewayPointer(string? pointerPath) => PointerPath = pointerPath;

    /// <summary>
    /// Finds current.txt from the front's own directory: both launch shapes sit under
    /// <c>Gateway/bin/</c> (<c>bin/live/&lt;build&gt;/</c> and Desktop's <c>bin/Release/net8.0/</c>).
    /// </summary>
    public static GatewayPointer Discover(string baseDirectory, Func<string, string?> env)
    {
        var over = env(PathEnv);
        if (!string.IsNullOrWhiteSpace(over)) return new GatewayPointer(over);
        for (var d = new DirectoryInfo(baseDirectory); d is not null; d = d.Parent)
        {
            if (d.Name.Equals("bin", StringComparison.OrdinalIgnoreCase))
                return new GatewayPointer(Path.Combine(d.FullName, "live", "current.txt"));
        }
        return new GatewayPointer(null);
    }

    /// <summary>
    /// The reading of a front with NO pointer (no Gateway/bin above it): a fact of its install, not
    /// a failed read. The relay does not count it as one (Relay.NotePointerRead).
    /// </summary>
    public const string NoPointer = "no Gateway/bin above the front; nothing to watch";

    /// <summary>
    /// TESTS ONLY: runs once the reading has taken its write time and before it reads the content.
    /// A registration a test lands HERE is one landing in the middle of a poll, deterministically.
    /// </summary>
    internal Action? AfterTimeTaken { get; set; }

    public PointerReading Read()
    {
        if (PointerPath is null) return new PointerReading(null, default, NoPointer);
        try
        {
            if (!File.Exists(PointerPath)) return new PointerReading(null, default, "pointer missing: " + PointerPath);
            // Share EVERYTHING: every open session's front polls this file, and File.ReadAllText's
            // FileShare.Read made register.ps1's write fail with "being used by another process"
            // whenever it landed inside a read (stress run 2026-11-14, 2 of 36 suite runs).
            // THE STAMP'S TWO HALVES COME FROM ONE FILE. The write time used to be read by PATH
            // before the content was opened, so a registration landing between the two (the
            // whole-file swap of gateway-pointer-write.ps1) produced "OLD time | NEW dll": a stamp
            // no registration ever wrote, and the front swapped twice for one registration (the
            // second child held for the whole probation). Read through the open handle, the time
            // and the content belong to the same file; a time that moves while the content is read
            // is a write in place, still in progress: not a stamp, the next poll reads it again.
            string dll;
            DateTime written;
            using (var fs = new FileStream(PointerPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                DateTime Written() => File.GetLastWriteTimeUtc(fs.SafeFileHandle);
                written = Written();
                AfterTimeTaken?.Invoke();
                using var sr = new StreamReader(fs, leaveOpen: true);
                dll = sr.ReadToEnd().Trim();
                if (Written() != written)
                    return new PointerReading(null, default, "pointer is being written; read again next poll");
            }
            if (dll.Length == 0) return new PointerReading(null, written, "pointer empty");
            return File.Exists(dll)
                ? new PointerReading(Path.GetFullPath(dll), written, null)
                : new PointerReading(null, written, "pointer names a missing DLL: " + dll);
        }
        catch (IOException ex) { return new PointerReading(null, default, "pointer unreadable: " + ex.Message); }
        catch (UnauthorizedAccessException ex) { return new PointerReading(null, default, "pointer unreadable: " + ex.Message); }
    }

    /// <summary>
    /// The build id of a gateway DLL: its <c>live/&lt;build&gt;</c> directory name, or for the Desktop
    /// slot the SLOT-BUILD.txt sync-gateway-slot.ps1 writes beside it.
    /// </summary>
    public static string BuildOf(string? dll)
    {
        if (string.IsNullOrEmpty(dll)) return "?";
        var dir = Path.GetDirectoryName(dll) ?? "";
        var marker = Path.Combine(dir, "SLOT-BUILD.txt");
        try
        {
            if (File.Exists(marker)) return "slot:" + File.ReadAllText(marker).Trim();
        }
        catch (IOException) { }
        return Path.GetFileName(dir);
    }
}
