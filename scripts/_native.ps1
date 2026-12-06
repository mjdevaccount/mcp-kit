# _native.ps1 -- Invoke-Native, the ONE way these scripts call a native executable.
#
# LOAD IT WITH THIS LINE AND NO OTHER (native-call-lint.ps1 checks the shape):
#
#     try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
#
# WHY IT EXISTS. Under $ErrorActionPreference = 'Stop', Windows PowerShell 5.1 turns the FIRST
# stderr line of a native command into a TERMINATING RemoteException whenever that command's
# stderr is redirected -- `2>$null`, `2>&1` and `*>$null` alike. The redirect decides where the
# text goes; it does not decide whether an error is raised. A missing executable is terminating
# too (CommandNotFoundException). Either way the script dies with exit 1 -- this family's
# FINDINGS code -- one line above the `exit 2` ("could not look") branch written to report
# exactly that failure. Measured 2026-09-21 in a real 5.1 host, console and redirected alike:
#
#     $ErrorActionPreference='Stop'; $x = & cmd /c "echo out & echo warn 1>&2 & exit 0" 2>$null
#     -> RemoteException: warn            (on a call that SUCCEEDED)
#     $ErrorActionPreference='Stop'; $x = & git no-such-subcmd          (no redirect)
#     -> no exception, $LASTEXITCODE = 1  (an UNredirected stderr is not the trigger)
#
# SEVEN hand-copies of the fix existed before this file (one per audit that hit it), plus a try/catch
# variant in thirteen registrars and three sites that were never fixed at all. Each copy was
# rediscovered live. The helper is the fix imported rather than remembered, and
# native-call-lint.ps1 is what makes the eighth copy a CI failure instead of an incident.
#
# THE CONTRACT. Invoke-Native { <one native command, NO redirect of its own> } returns
#
#     .Out  [string[]]  stdout lines. ALWAYS an array, possibly empty -- never $null, because
#                       `@($null).Count` is ONE and a null here has already disguised a failure
#                       as a one-line success in the first consumer (its registrars, 2026-09-20).
#     .Err  [string[]]  stderr lines, plus the exception text if the command could not start.
#     .All  [string[]]  both, for callers that print or scan the whole thing. Each stream keeps
#                       its own order; the INTERLEAVING between them is not guaranteed (two
#                       pipes, read separately -- measured: out1,warn,out2 on one run and
#                       out1,out2,warn on the next). `2>&1 | Out-String` never promised more.
#     .Rc               the native exit code, or $null if the command NEVER RAN (not found, or
#                       the block threw). `$null -ne 0` is true, so `if ($r.Rc -ne 0)` treats
#                       "never ran" as failure without a second test -- fail CLOSED by default.
#
# It never throws on a nonzero exit or on stderr, and the caller's $ErrorActionPreference is
# untouched on return: the 'Continue' below is a LOCAL of this function's scope, so it vanishes
# when the function returns -- including when the block throws. No try/finally to forget.
#
# HOW IT MUST BE LOADED, AND WHY BOTH HALVES MATTER.
#   * DOT-SOURCED, never Import-Module. The block you pass is bound to YOUR session state; a
#     module function's 'Continue' would live in the module's and never reach the block.
#   * Through the try/catch line above. A missing or unparseable _native.ps1 is itself
#     terminating under 'Stop', and without the catch the caller would die with exit 1 -- the
#     very defect this file removes, relocated to the line that loads the fix. The Get-Command
#     half covers the third shape: a truncated copy that PARSES but defines nothing loads
#     silently, and the first call then died with exit 1 in fifteen callers (found in review).
#   * THIS FILE HAS NO param() BLOCK AND NO TOP-LEVEL CODE, ONLY THE FUNCTION. Dot-sourcing runs
#     its top level in the CALLER'S scope, so a `param([switch]$SelfTest)` here would reset the
#     caller's own $SelfTest to $false. The lint enforces this shape; the
#     proofs live in native-call-lint.ps1 -SelfTest, which is where a test of this file can run
#     without being dot-sourced into something.
#
# BLOCK HYGIENE. Variables in the block resolve through PowerShell's dynamic scope, so the block
# sees this function's locals first. Every local here is named $__nat_* for that reason; do not
# name your own variables that way. One native command per block: .Rc is the LAST exit code.
# Do not redirect inside the block -- `2>$null` there discards the stderr .Err exists to carry.
#
# ASCII ONLY. PS 5.1 reads a BOM-less file as cp1252; one em dash is four parse errors.

function Invoke-Native {
    param([Parameter(Mandatory = $true, Position = 0)][scriptblock]$__nat_block)
    $ErrorActionPreference = 'Continue'
    # pwsh 7.3+: a profile that turns this on would add a synthetic error record per nonzero
    # exit. Harmless under 'Continue', but it is not stderr, so keep it out of .Err.
    $PSNativeCommandUseErrorActionPreference = $false
    $__nat_out = New-Object System.Collections.Generic.List[string]
    $__nat_err = New-Object System.Collections.Generic.List[string]
    $__nat_all = New-Object System.Collections.Generic.List[string]
    $__nat_rc = $null
    try {
        # Cleared first, so a block that never reaches a native command cannot hand back the
        # PREVIOUS command's exit code as its own.
        $global:LASTEXITCODE = $null
        foreach ($__nat_item in @(& $__nat_block 2>&1)) {
            if ($__nat_item -is [System.Management.Automation.ErrorRecord]) {
                $__nat_line = [string]$__nat_item.Exception.Message
                $__nat_err.Add($__nat_line)
            } else {
                $__nat_line = [string]$__nat_item
                $__nat_out.Add($__nat_line)
            }
            $__nat_all.Add($__nat_line)
        }
        $__nat_rc = $global:LASTEXITCODE
    } catch {
        # Could not start (CommandNotFoundException) or the block itself threw. .Rc stays $null.
        $__nat_err.Add([string]$_.Exception.Message)
        $__nat_all.Add([string]$_.Exception.Message)
        $__nat_rc = $null
    }
    [pscustomobject]@{
        Out = [string[]]$__nat_out.ToArray()
        Err = [string[]]$__nat_err.ToArray()
        All = [string[]]$__nat_all.ToArray()
        Rc  = $__nat_rc
    }
}

# THE SSH TRANSPORT IS PINNED, NOT RESOLVED. Measured 2026-10-20: a PowerShell started from a
# Git Bash (the Claude Code Bash tool, a terminal) inherits bash's PATH, which carries
# a bash-only ssh shim directory FIRST (a bridge to the Windows agent, put there for bash) and
# MSYS Git\usr\bin second. `ssh` then resolves to the extensionless sh shim; PowerShell hands it
# to ShellExecute, which prints nothing and sets NO $LASTEXITCODE -- a remote-host audit reported
# "could not reach <host> over ssh (rc=)" for a host that answered Git Bash fine. With the shim
# gone, the next hit is MSYS ssh.exe, which cannot reach the Windows ssh-agent (publickey denied).
# No shim-directory fix reaches that second hit, so the caller pins the binary instead.
# A function outranks every PATH entry, so a bare `ssh`/`scp` in any script that loads this file
# runs the Windows OpenSSH binary whatever launched it. native-call-lint N5 refuses a bare ssh/scp
# in a script that does not load this file, and any bare ssh.exe/scp.exe (those names are not pinned).
# Pipeline input is NOT forwarded: pass data as args. @args through a simple function also eats a
# bare `--` and splits `-p:9` into `-p:` `9` (found in review): write `-p 9`, quote `'--'`.
function ssh { & "$env:SystemRoot\System32\OpenSSH\ssh.exe" @args }
function scp { & "$env:SystemRoot\System32\OpenSSH\scp.exe" @args }

# INVOKE-NATIVEBOUNDED -- a native call with a WALL-CLOCK bound, for a command that can hang.
#
#     $r = Invoke-NativeBounded -FilePath "$env:SystemRoot\System32\OpenSSH\ssh.exe" `
#              -ArgumentList @('-o', 'BatchMode=yes', 'host-a', 'exit') -TimeoutSeconds 20
#
# WHY IT EXISTS. Measured 2026-11-04: ten processes alive up to 77 HOURS, every one an
# ssh-paths-audit.ps1 powershell holding an `ssh ... <alias>-lan exit` that never returned.
# ConnectTimeout bounds the TCP connect and the key exchange; the ServerAlive pair bounds an
# established session that goes silent; nothing bounds authentication and session setup, and
# Windows OpenSSH sticks there (fleet-refresh-watch.ps1 measured the same window on 2026-09-01,
# with every option set). Task Scheduler's ExecutionTimeLimit then kills only the wscript host
# (run-hidden.vbs): the powershell and its ssh outlive it, the status file keeps its last value,
# and the task reads healthy. The bound has to live in the process that owns the child.
# (Since 2026-12-03 run-hidden.vbs's watchdog makes the TASK's limit reach the payload tree too --
# but that limit is the whole run's; this per-command bound is still what stops one hung ssh
# from eating it.)
#
# THE CONTRACT is Invoke-Native's -- .Out .Err .All always arrays, .Rc $null when the command
# never ran -- plus .TimedOut. A command killed at the bound has .TimedOut = $true and .Rc = $null:
# it did not finish, so it has no exit code, and `$r.Rc -ne 0` still fails it CLOSED. Stdin is
# redirected and closed at once (ssh -n's effect): nothing here can wait on a console that is not
# there. The kill is a TREE kill (taskkill /T), so a child the command spawned dies with it.
#
# ARGUMENTS are quoted for the MSVC command-line parser (CommandLineToArgvW rules), because
# .NET Framework's ProcessStartInfo takes ONE string: an argument with a space or a quote is
# wrapped, embedded quotes escaped, and backslashes before a quote doubled. Plain tokens pass as is.
function Invoke-NativeBounded {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [Parameter(Mandatory = $true)][ValidateRange(1, 86400)][int]$TimeoutSeconds
    )
    $__nb_quoted = @(foreach ($__nb_a in $ArgumentList) {
        if ($__nb_a -ne '' -and $__nb_a -notmatch '[\s"]') { $__nb_a; continue }
        '"' + (($__nb_a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    })
    $__nb_psi = New-Object System.Diagnostics.ProcessStartInfo
    $__nb_psi.FileName = $FilePath
    $__nb_psi.Arguments = ($__nb_quoted -join ' ')
    $__nb_psi.UseShellExecute = $false
    $__nb_psi.CreateNoWindow = $true
    $__nb_psi.RedirectStandardInput = $true
    $__nb_psi.RedirectStandardOutput = $true
    $__nb_psi.RedirectStandardError = $true
    $__nb_p = $null
    try {
        $__nb_p = [System.Diagnostics.Process]::Start($__nb_psi)
    } catch {
        $__nb_m = [string]$_.Exception.Message
        return [pscustomobject]@{ Out = [string[]]@(); Err = [string[]]@($__nb_m); All = [string[]]@($__nb_m); Rc = $null; TimedOut = $false }
    }
    try {
        $__nb_p.StandardInput.Close()
        # Both pipes drain on their own tasks: a child that fills one pipe while we wait on the
        # other would deadlock, and that hang would be ours.
        $__nb_ot = $__nb_p.StandardOutput.ReadToEndAsync()
        $__nb_et = $__nb_p.StandardError.ReadToEndAsync()
        $__nb_done = $__nb_p.WaitForExit($TimeoutSeconds * 1000)
        if (-not $__nb_done) {
            $null = Invoke-Native { taskkill /T /F /PID $__nb_p.Id }
            try { if (-not $__nb_p.HasExited) { $__nb_p.Kill() } } catch { }
            $null = $__nb_p.WaitForExit(5000)
        }
        # WaitForExit() does NOT wait for ReadToEndAsync (only for BeginOutputReadLine), and a
        # descendant that inherited the pipes keeps them open after the command exits. So each
        # reader gets a bounded wait, and a reader that did not finish is SAID in .Err: "could
        # not read the output" must never look like "the command wrote nothing" (reviewer, row 494).
        $__nb_split = { param($s) if ($s) { @(($s -replace "`r", '') -split "`n" | Where-Object { $_ -ne '' }) } else { @() } }
        $__nb_oDone = $__nb_ot.Wait(5000)
        $__nb_eDone = $__nb_et.Wait(5000)
        $__nb_out = [string[]]@(& $__nb_split $(if ($__nb_oDone) { $__nb_ot.Result } else { '' }))
        $__nb_err = [string[]]@(& $__nb_split $(if ($__nb_eDone) { $__nb_et.Result } else { '' }))
        if (-not $__nb_oDone) { $__nb_err = [string[]]@($__nb_err + "stdout NOT READ: a process still holds the pipe 5s after $FilePath ended") }
        if (-not $__nb_eDone) { $__nb_err = [string[]]@($__nb_err + "stderr NOT READ: a process still holds the pipe 5s after $FilePath ended") }
        if (-not $__nb_done) { $__nb_err = [string[]]@($__nb_err + "killed after ${TimeoutSeconds}s: $FilePath did not exit") }
        [pscustomobject]@{
            Out = $__nb_out
            Err = $__nb_err
            All = [string[]]@($__nb_out + $__nb_err)
            Rc = $(if ($__nb_done) { $__nb_p.ExitCode } else { $null })
            TimedOut = (-not $__nb_done)
        }
    } finally {
        $__nb_p.Dispose()
    }
}
