namespace Mcp.Gateway.Front.Tests;

/// <summary>
/// A test of a WINDOWS guard (job object, protected pid, handle inheritance). Off Windows it is
/// reported SKIPPED -- never an early `return` that reads as PASSED (review 2026-11-14: CI ran
/// these on Linux only, where they passed without running a line). The REQUIRED Windows CI job
/// (ci.yml powershell-lint, its Gateway.Front steps) fails if any test is skipped there.
/// </summary>
/// <remarks>
/// xunit.v3's FactAttribute records the test's source location from compiler-supplied caller
/// arguments; they are forwarded here so each [WindowsFact] reports ITS file and line, not this one.
/// </remarks>
public sealed class WindowsFactAttribute : FactAttribute
{
    public WindowsFactAttribute(
        [System.Runtime.CompilerServices.CallerFilePath] string? sourceFilePath = null,
        [System.Runtime.CompilerServices.CallerLineNumber] int sourceLineNumber = -1)
        : base(sourceFilePath, sourceLineNumber)
    {
        if (!OperatingSystem.IsWindows())
            Skip = "Windows-only guard: cannot fire on " + System.Runtime.InteropServices.RuntimeInformation.OSDescription;
    }
}
