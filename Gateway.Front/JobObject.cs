using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;

namespace Mcp.Gateway.Front;

/// <summary>
/// A Windows job object with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE. Every child the front starts is
/// assigned to it, and the handle is held for the front's lifetime, so when the front exits for
/// ANY reason -- including TerminateProcess by the client -- the kernel closes the handle and ends
/// the children. Without it, a hard-killed front would leave a child whose parent is gone: the
/// <c>orphaned</c> class stale-process-scan.ps1 exists to catch. (Normal shutdown never relies on
/// this: the front closes each child's stdin and the SDK host exits on EOF.)
///
/// Nested jobs are supported since Windows 8, so this works when the client already put the
/// front in a job of its own.
/// </summary>
[SupportedOSPlatform("windows")]
public sealed class JobObject
{
    private readonly IntPtr _handle;

    private JobObject(IntPtr handle) => _handle = handle;

    public static JobObject? TryCreateKillOnClose()
    {
        var h = CreateJobObjectW(IntPtr.Zero, null);
        if (h == IntPtr.Zero) return null;
        var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        var size = Marshal.SizeOf<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>();
        var ptr = Marshal.AllocHGlobal(size);
        try
        {
            Marshal.StructureToPtr(info, ptr, false);
            if (!SetInformationJobObject(h, JobObjectExtendedLimitInformation, ptr, (uint)size))
            {
                CloseHandle(h);
                return null;
            }
        }
        finally { Marshal.FreeHGlobal(ptr); }
        // Never closed: the handle's lifetime IS the front's lifetime, which is the point.
        return new JobObject(h);
    }

    public bool Assign(Process p) => AssignProcessToJobObject(_handle, p.Handle);

    /// <summary>Tests only: what the kernel does when the front dies, without killing the test host.</summary>
    internal void CloseForTest() => CloseHandle(_handle);

    /// <summary>Is <paramref name="p"/> in ANY job (the nested-job case the tests set up)?</summary>
    internal static bool IsInAnyJob(Process p) => IsProcessInJob(p.Handle, IntPtr.Zero, out var inJob) && inJob;

    /// <summary>Tests only: put <paramref name="p"/> in a fresh job with no limits (nesting).</summary>
    internal static bool AssignToPlainJob(Process p)
    {
        var h = CreateJobObjectW(IntPtr.Zero, null);
        return h != IntPtr.Zero && AssignProcessToJobObject(h, p.Handle);
    }

    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000;

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObjectW(IntPtr attrs, string? name);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint length);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr h);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool result);
}

/// <summary>
/// The front's OWN stdio handles must not be inherited by its children. Process.Start with
/// redirected streams calls CreateProcess with bInheritHandles=TRUE, so every inheritable handle
/// the front holds goes to every child -- including the write end of the CLIENT's stdout pipe. If a
/// child then outlived the front (job assignment failed), the client would not see EOF on the
/// server's stdout until that child exited too. The children get their own redirected pipes; they
/// never need ours.
/// </summary>
[SupportedOSPlatform("windows")]
public static class StdHandles
{
    private const int StdInput = -10, StdOutput = -11, StdError = -12;
    private const uint HandleFlagInherit = 0x1;

    /// <summary>Clears HANDLE_FLAG_INHERIT on stdin/stdout/stderr. Returns how many were cleared.</summary>
    public static int MakeNonInheritable()
    {
        var n = 0;
        foreach (var which in new[] { StdInput, StdOutput, StdError })
        {
            var h = GetStdHandle(which);
            if (h == IntPtr.Zero || h == new IntPtr(-1)) continue;
            if (SetHandleInformation(h, HandleFlagInherit, 0)) n++;
        }
        return n;
    }

    /// <summary>Is the given std handle inheritable right now? (tests)</summary>
    internal static bool IsInheritable(int which) =>
        GetHandleInformation(GetStdHandle(which), out var flags) && (flags & HandleFlagInherit) != 0;

    internal const int Output = StdOutput;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int which);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetHandleInformation(IntPtr h, out uint flags);
}
