using System.Diagnostics;
using System.Text;

namespace Mcp.Gateway.Front;

/// <summary>Composition root of the front role: real stdio, real processes, the real state file.</summary>
public static class GatewayFront
{
    /// <param name="ownDll">The DLL this front was launched from: the child of last resort when current.txt is unusable.</param>
    /// <param name="config">The host's names (<see cref="FrontConfig"/>); null = none.</param>
    public static async Task<int> RunAsync(string ownDll, FrontConfig? config = null)
    {
        config ??= new FrontConfig();
        var errLock = new object();
        void Err(string s)
        {
            lock (errLock) Console.Error.WriteLine(s);
        }
        void Log(string s) => Err("[gateway-front " + Environment.ProcessId + "] " + s);

        // Our stdio must not leak into children (StdHandles: a child holding the client's stdout
        // pipe would delay the client's EOF if it ever outlived us).
        if (OperatingSystem.IsWindows()) StdHandles.MakeNonInheritable();

        // AN ADDITIONAL GUARD, NOT THE FIX: no pipe parks a pool thread any more (ProcessChild,
        // the client stdin thread) and the write timeout counts only time in the pipe. A floor
        // keeps a small (DOTNET_PROCESSOR_COUNT=1, <= 4 core) host from waiting on thread
        // injection (~2/s) for the relay's ordinary continuations.
        ThreadPool.GetMinThreads(out var minWorkers, out var minIo);
        ThreadPool.SetMinThreads(Math.Max(minWorkers, 8), minIo);

        var env = (Func<string, string?>)Environment.GetEnvironmentVariable;
        var pointer = GatewayPointer.Discover(AppContext.BaseDirectory, env);
        var sink = OpenStateSink(FrontStateFile.DefaultDir(env), Log);

        DateTime started;
        using (var me = Process.GetCurrentProcess()) started = me.StartTime.ToUniversalTime();
        var state = new FrontState
        {
            FrontPid = Environment.ProcessId,
            FrontStarted = started,
            FrontDll = ownDll,
            Pointer = pointer.PointerPath,
        };

        var stdin = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
        var stdout = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = false };
        var childEnv = ChildEnvironment.FromProcess(config);
        var launcher = new ProcessChildLauncher(Err, useJob: env(ProcessChildLauncher.NoJobEnv) != "1");
        var relay = new Relay(stdin, stdout, launcher, childEnv.Build, pointer.Read, ownDll, sink, state, Log,
            new RelayOptions { ProductName = config.ProductName });
        return await relay.RunAsync().ConfigureAwait(false);
    }

    /// <summary>
    /// Telemetry housekeeping must NEVER abort the session: any failure here means "no state file",
    /// which the census reports as front_unreported, and the session still gets its tools.
    /// </summary>
    internal static IFrontStateSink OpenStateSink(string stateDir, Action<string> log)
    {
        try { FrontStateFile.PruneDead(stateDir, log); }
        catch (Exception ex) { log("prune failed (" + ex.GetType().Name + "); continuing"); }
        try { return new FrontStateFile(stateDir, Environment.ProcessId, log); }
        catch (Exception ex)
        {
            log("no state dir (" + ex.GetType().Name + "); the census will report this front as front_unreported");
            return NullSink.Instance;
        }
    }

    private sealed class NullSink : IFrontStateSink
    {
        public static readonly NullSink Instance = new();
        public void Write(FrontState state) { }
        public void Remove() { }
    }
}
