using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Threading.Channels;

namespace Mcp.Gateway.Front;

/// <summary>One running gateway child, as the relay sees it: newline-delimited JSON-RPC in and out.</summary>
public interface IChildConnection : IAsyncDisposable
{
    int Pid { get; }
    string Dll { get; }

    /// <summary>Next line from the child's stdout, or null at EOF.</summary>
    Task<string?> ReadLineAsync(CancellationToken ct);

    /// <summary>
    /// QUEUES one line for the child's stdin and returns at once -- it never blocks the caller, so a
    /// child that stopped reading cannot hold whoever writes. Lines reach the child in CALL order.
    /// The task completes when the line is in the pipe, and faults (IOException) when stdin is
    /// closed or broken. A cancelled token drops a line still waiting its turn; one already in the
    /// pipe cannot be taken back.
    /// </summary>
    Task WriteLineAsync(string line, CancellationToken ct);

    /// <summary>
    /// How long the write now IN THE PIPE has been running; null when none is. A line waiting its
    /// turn is not running. The hung-child timeout counts only this, so a write that waited for a
    /// thread, or behind a slow but moving one, is never mistaken for a child that stopped reading.
    /// </summary>
    TimeSpan? WriteRunningFor { get; }

    /// <summary>Close the child's stdin. The SDK's single-session host stops on stdin EOF.</summary>
    void CloseInput();

    /// <summary>Completes when the child process has exited.</summary>
    Task Exited { get; }

    void Kill();
}

public interface IChildLauncher
{
    /// <summary>Start <paramref name="dll"/> in the serve role with exactly <paramref name="env"/>.</summary>
    IChildConnection Launch(string dll, IReadOnlyDictionary<string, string> env);
}

/// <summary>
/// The real launcher: <c>dotnet &lt;dll&gt; --serve</c>, stdio redirected, every child inside a
/// kill-on-close job object (Windows) so a front that is hard-killed leaves no orphan behind.
/// </summary>
public sealed class ProcessChildLauncher : IChildLauncher
{
    /// <summary>
    /// DIAGNOSTICS ONLY: 1 = do not put children in the kill-on-close job, to reproduce what a
    /// failed assignment looks like (the census then sees an orphan when the front is killed).
    /// </summary>
    public const string NoJobEnv = "MCP_GATEWAY_FRONT_NO_JOB";

    private readonly JobObject? _job;
    private readonly string _host;
    private readonly Action<string> _stderr;
    private readonly TimeProvider _time;

    /// <param name="time">The clock WriteRunningFor is read on: the relay's (TimeProvider.System in production).</param>
    public ProcessChildLauncher(Action<string> stderr, string? host = null, bool useJob = true, TimeProvider? time = null)
    {
        _stderr = stderr;
        _time = time ?? TimeProvider.System;
        _host = host ?? ResolveDotnetHost();
        _job = useJob && OperatingSystem.IsWindows() ? JobObject.TryCreateKillOnClose() : null;
        if (OperatingSystem.IsWindows() && useJob && _job is null)
            _stderr("[gateway-front] could not create a kill-on-close job; children can outlive a killed front");
    }

    /// <summary>The job every child is assigned to (tests: close it to prove kill-on-close).</summary>
    internal JobObject? Job => _job;

    /// <summary>The front runs as <c>dotnet Mcp.Gateway.dll</c>, so its own process path is the host.</summary>
    internal static string ResolveDotnetHost()
    {
        var self = Environment.ProcessPath;
        if (self is not null && Path.GetFileNameWithoutExtension(self).Equals("dotnet", StringComparison.OrdinalIgnoreCase))
            return self;
        return "dotnet";
    }

    public IChildConnection Launch(string dll, IReadOnlyDictionary<string, string> env)
    {
        var psi = new ProcessStartInfo(_host)
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = new UTF8Encoding(false),
            StandardErrorEncoding = new UTF8Encoding(false),
            WorkingDirectory = Directory.GetCurrentDirectory(),
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add(dll);
        psi.ArgumentList.Add(FrontInfo.ServeArg);
        psi.Environment.Clear();
        foreach (var (k, v) in env) psi.Environment[k] = v;

        var p = new Process { StartInfo = psi, EnableRaisingEvents = true };
        var exited = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        p.Exited += (_, _) => exited.TrySetResult();
        p.Start();
        // A child outside the job outlives a hard-killed front. Said, not swallowed: the census
        // then reports it as `orphaned` if that ever happens.
        if (OperatingSystem.IsWindows() && _job is not null && !_job.Assign(p))
            _stderr("[gateway-front] child pid " + p.Id + " is NOT in a kill-on-close job; it can outlive a killed front");
        if (p.HasExited) exited.TrySetResult();
        return new ProcessChild(p, dll, exited, _stderr, _time);
    }

    /// <summary>
    /// A child process whose three pipes are each served by a DEDICATED thread, never the thread
    /// pool (review 2026-11-14, third: finding 4). Process's pipes are opened for SYNCHRONOUS I/O
    /// on Windows, so ReadLineAsync / WriteAsync / BeginErrorReadLine each parked a pool thread in a
    /// blocking ReadFile/WriteFile: two per idle child for as long as it lived, and every write a
    /// pool hop. Integrate-before-write: Process exposes no overlapped handles, and
    /// System.IO.Pipelines over these streams makes the same blocking call on the same pool, so a
    /// thread per pipe is the fix at the cause. stdout lines reach the relay through a bounded
    /// channel (the child's pipe still back-pressures); stdin writes are queued, run in call order,
    /// and expose how long the one now in the pipe has been running (WriteRunningFor).
    /// </summary>
    private sealed class ProcessChild : IChildConnection
    {
        private readonly Process _p;
        private readonly string _dll;
        private readonly TaskCompletionSource _exited;
        private readonly Action<string> _stderr;
        private readonly Channel<string> _out = Channel.CreateBounded<string>(new BoundedChannelOptions(256) { SingleReader = true, SingleWriter = true });
        private readonly BlockingCollection<QueuedWrite> _in = new(new ConcurrentQueue<QueuedWrite>());
        private readonly object _inLock = new();
        private readonly TimeProvider _time;
        private long _writeStarted;   // _time timestamp of the write in the pipe NOW; 0 = none

        /// <summary>One queued stdin line; a null Line is "close stdin" (after everything queued before it).</summary>
        private sealed record QueuedWrite(string? Line, TaskCompletionSource Done, CancellationToken Ct);

        public ProcessChild(Process p, string dll, TaskCompletionSource exited, Action<string> stderr, TimeProvider time)
        {
            _time = time;
            _p = p;
            _dll = dll;
            _exited = exited;
            _stderr = stderr;
            Pid = p.Id;
            Start("out", ReadOut);
            Start("err", ReadErr);
            Start("in", WriteIn);
        }

        public int Pid { get; }
        public string Dll => _dll;
        public Task Exited => _exited.Task;

        public TimeSpan? WriteRunningFor
        {
            get
            {
                var t = Volatile.Read(ref _writeStarted);
                return t == 0 ? null : _time.GetElapsedTime(t);
            }
        }

        private void Start(string pipe, Action body) =>
            new Thread(() =>
            {
                // NOTHING may escape a dedicated thread: an unhandled exception there ends the process.
                try { body(); } catch (Exception) { }
            }) { IsBackground = true, Name = "gwf-child-" + Pid + "-" + pipe }.Start();

        private void ReadOut()
        {
            try
            {
                string? line;
                while ((line = _p.StandardOutput.ReadLine()) is not null)
                {
                    if (!_out.Writer.TryWrite(line)) _out.Writer.WriteAsync(line).AsTask().GetAwaiter().GetResult();
                }
            }
            catch (Exception) { /* a broken pipe, a disposed Process, a closed channel: EOF for the relay */ }
            finally { _out.Writer.TryComplete(); }
        }

        private void ReadErr()
        {
            string? line;
            while ((line = _p.StandardError.ReadLine()) is not null) _stderr(line);
        }

        private void WriteIn()
        {
            foreach (var w in _in.GetConsumingEnumerable())
            {
                if (w.Ct.IsCancellationRequested)
                {
                    w.Done.TrySetCanceled(w.Ct);
                    continue;
                }
                Volatile.Write(ref _writeStarted, _time.GetTimestamp());
                try
                {
                    if (w.Line is null) _p.StandardInput.Close();
                    else _p.StandardInput.Write(w.Line + "\n");   // AutoFlush: one WriteFile per line
                    w.Done.TrySetResult();
                }
                catch (Exception ex)
                {
                    w.Done.TrySetException(ex as IOException ?? new IOException("child stdin write failed (" + ex.GetType().Name + ")", ex));
                }
                finally { Volatile.Write(ref _writeStarted, 0); }
            }
        }

        public Task<string?> ReadLineAsync(CancellationToken ct) => ReadCoreAsync(ct);

        private async Task<string?> ReadCoreAsync(CancellationToken ct)
        {
            try { return await _out.Reader.ReadAsync(ct).ConfigureAwait(false); }
            catch (ChannelClosedException) { return null; }
        }

        public Task WriteLineAsync(string line, CancellationToken ct) => Enqueue(line, ct);

        private Task Enqueue(string? line, CancellationToken ct)
        {
            // RunContinuationsAsynchronously: the relay's continuation must never run on (and so
            // never block) the pipe's own thread.
            var w = new QueuedWrite(line, new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously), ct);
            lock (_inLock)
            {
                if (_in.IsAddingCompleted) return Task.FromException(new IOException("child stdin is closed"));
                _in.Add(w);
                if (line is null) _in.CompleteAdding();
            }
            return w.Done.Task;
        }

        public void CloseInput() => _ = Enqueue(null, CancellationToken.None);

        public void Kill()
        {
            try { if (!_p.HasExited) _p.Kill(entireProcessTree: true); } catch (InvalidOperationException) { } catch (System.ComponentModel.Win32Exception) { }
        }

        public ValueTask DisposeAsync()
        {
            // A Process disposed before it raised Exited never raises it: settle the task here, or a
            // waiter on Exited sits out its whole grace (the 10s session-close stall, 2026-11-14).
            try { if (_p.HasExited) _exited.TrySetResult(); } catch (InvalidOperationException) { } catch (System.ComponentModel.Win32Exception) { }
            _out.Writer.TryComplete();
            lock (_inLock) _in.CompleteAdding();
            _p.Dispose();
            return ValueTask.CompletedTask;
        }
    }
}
