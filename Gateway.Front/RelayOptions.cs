namespace Mcp.Gateway.Front;

public sealed record RelayOptions
{
    /// <summary>The default <see cref="ProductName"/>.</summary>
    public const string DefaultProductName = "MCP gateway";

    /// <summary>The front's name in client-visible errors (<see cref="FrontConfig.ProductName"/>).</summary>
    public string ProductName { get; init; } = DefaultProductName;

    /// <summary>How often current.txt is read. A swap lands within one interval plus a child start.</summary>
    public TimeSpan PollInterval { get; init; } = TimeSpan.FromSeconds(5);

    /// <summary>How long a new child gets to answer the replayed initialize before the swap is failed.</summary>
    public TimeSpan InitTimeout { get; init; } = TimeSpan.FromSeconds(60);

    /// <summary>
    /// How long a retired child may keep answering requests it accepted before the swap. Past it,
    /// each still-open request gets a JSON-RPC ERROR naming the swap (never silence), then the
    /// child is closed. Long on purpose: a deploy-style tool call can run for many minutes.
    /// </summary>
    public TimeSpan DrainTimeout { get; init; } = TimeSpan.FromMinutes(30);

    /// <summary>How long a child gets to exit after stdin EOF before it is killed (it is our own child).</summary>
    public TimeSpan ExitGrace { get; init; } = TimeSpan.FromSeconds(10);

    /// <summary>How long a request stays PARKED when no child is live (a crash being respawned) before it gets an error.</summary>
    public TimeSpan NoChildWait { get; init; } = TimeSpan.FromSeconds(90);

    /// <summary>
    /// An active child that exits within this of starting counts as a failed start: the respawn
    /// waits out RetryBackoff instead of looping. One that ran longer is respawned at once.
    /// </summary>
    public TimeSpan CrashLoopWindow { get; init; } = TimeSpan.FromSeconds(30);

    /// <summary>Backoff after consecutive failed swaps. A NEW registration skips it.</summary>
    public IReadOnlyList<TimeSpan> RetryBackoff { get; init; } =
        [TimeSpan.FromSeconds(30), TimeSpan.FromMinutes(2), TimeSpan.FromMinutes(5), TimeSpan.FromMinutes(15)];

    /// <summary>
    /// After a REGISTERED swap the old child stays alive (idle) this long: a new build that dies
    /// within it sends the session back to the old child and is marked bad.
    /// </summary>
    public TimeSpan ProbationWindow { get; init; } = TimeSpan.FromSeconds(60);

    /// <summary>How long a cancelled call may still be answered before its id is released from the child.</summary>
    public TimeSpan CancelGrace { get; init; } = TimeSpan.FromSeconds(5);

    /// <summary>How often the watcher's heartbeat is written to the state file (the census reads its age).</summary>
    public TimeSpan Heartbeat { get; init; } = TimeSpan.FromSeconds(60);

    /// <summary>
    /// How long ONE write to a child's stdin may take. A child that reads its input completes a
    /// write in milliseconds; one that stopped reading leaves the pipe full and the write blocked
    /// forever -- and a blocked synchronous pipe write ignores its cancellation token. Past this the
    /// child counts as GONE: it is killed, the request being written gets a JSON-RPC error, and
    /// routing goes on (review 2026-11-14: a hung old child wedged the dispatcher, the swap's
    /// flush and the watcher, and new calls got neither an answer nor an error).
    /// </summary>
    public TimeSpan ChildWriteTimeout { get; init; } = TimeSpan.FromSeconds(10);

    /// <summary>At session close, how long what the client wrote last may take to reach a child. Never longer.</summary>
    public TimeSpan ShutdownFlush { get; init; } = TimeSpan.FromMilliseconds(500);
}
