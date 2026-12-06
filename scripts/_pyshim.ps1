# _pyshim.ps1 -- the ONE python resolver for scheduled-task shims (dot-source it).
#
# run-hidden.vbs launches `powershell.exe -File <script>` and nothing else, so every Python script
# a task runs needs a few lines in front of it; this file holds them once, the logic stays in
# Python:
#   - the script must exist, else exit 2 (a task that runs nothing must not read as clean);
#   - THE LOCKED INTERPRETER: <project>\.venv, built from <project>\uv.lock by checkout-sync
#     (`uv sync --locked`, after its fast-forward). <project> is the CALLING script's directory
#     unless -Project says otherwise. A missing venv is exit 2 with what was left UNCHECKED, never a
#     quiet fall back to a shared system interpreter: a check graded by unlocked code must not read
#     as clean;
#   - no interpreter = exit 2 with what was left UNCHECKED, never 1.
# The caller runs `Invoke-LockedPython $py $script ...` and `exit $LASTEXITCODE` itself, so exit
# codes pass through unchanged (0 clean, 1 findings, 2 could not look) and Python's output is not
# captured here.
#
# ONE PROCESS, NOT TWO. On Windows a venv's Scripts\python.exe is CPython's venvlauncher.exe: every
# run of it starts a SECOND python.exe -- the base interpreter named by pyvenv.cfg `home`, with
# __PYVENV_LAUNCHER__ set to the venv's python.exe -- and waits on it. Every scheduled run is then
# two interpreter processes, each scanned by the antivirus. Invoke-LockedPython does what the
# launcher does, from this process: the base interpreter with __PYVENV_LAUNCHER__ set for that ONE
# call, restored after. Measured both ways: the same sys.executable, sys.prefix and site-packages
# on sys.path, no base site-packages, and CPython strips the variable at startup either way, so no
# grandchild inherits it. A venv of symlinks would be one process too (venv --symlinks), but that
# needs the symlink privilege (WinError 1314 without it).
# FAIL-CLOSED: CPython documents __PYVENV_LAUNCHER__ as a variable for "launchers that run Python
# as a subprocess" -- which is what this is -- and not for users. If a future CPython stops honouring
# it, the base interpreter would run as ITSELF, with the shared system site-packages: a check
# graded by unlocked code, reading as clean. checkout-sync probes it after every venv sync
# (Test-LockedPythonBypass); a probe that disagrees writes .venv\launcher-only, every call here
# then goes back through the launcher, and checkout-sync reports `venv-launcher-only`.

# The base interpreter that a venv launcher would start (pyvenv.cfg `home`\python.exe),
# or $null: off Windows (no launcher there), no pyvenv.cfg, no `home`, no python.exe in it, or --
# unless -IgnoreMarker -- the probe's launcher-only marker beside pyvenv.cfg.
function Get-LockedBasePython([string]$Py, [switch]$IgnoreMarker) {
    # not rooted = not a venv path (doc-rot-sweep falls back to bare 'python' with no venv)
    if ($env:OS -ne 'Windows_NT' -or -not $Py -or -not [IO.Path]::IsPathRooted($Py)) { return $null }
    $venv = Split-Path -Parent (Split-Path -Parent $Py)
    if (-not $IgnoreMarker -and (Test-Path -LiteralPath (Join-Path $venv 'launcher-only'))) { return $null }
    $cfg = Join-Path $venv 'pyvenv.cfg'
    if (-not (Test-Path -LiteralPath $cfg -PathType Leaf)) { return $null }
    $hm = $null
    foreach ($ln in [IO.File]::ReadAllLines($cfg)) { if ($ln -match '^\s*home\s*=\s*(.+?)\s*$') { $hm = $Matches[1] } }
    if (-not $hm) { return $null }
    $base = Join-Path $hm 'python.exe'
    if (Test-Path -LiteralPath $base -PathType Leaf) { return $base }
    return $null
}

# `Invoke-LockedPython $py <args...>` == `& $py <args...>` in ONE process (header). A SIMPLE function
# on purpose: $args takes `--act`, `-x` and the like verbatim, where an advanced function's binder
# would read them as its own parameters. $LASTEXITCODE and the output stream pass through.
# TWO FORMS PASS DIFFERENTLY from `& $py` (PowerShell's call parser, not this body; reviewer 1057):
# a bare `--` is consumed, and `-name:value` arrives split as `-name:` `value`. No caller uses
# either; quote them ('--', '-name:value') if one ever must.
function Invoke-LockedPython {
    $py = [string]$args[0]
    $rest = @(if ($args.Count -gt 1) { $args[1..($args.Count - 1)] })
    $base = Get-LockedBasePython $py
    if (-not $base) { & $py @rest; return }
    $had = Test-Path Env:__PYVENV_LAUNCHER__
    $prev = $env:__PYVENV_LAUNCHER__
    $env:__PYVENV_LAUNCHER__ = $py
    try { & $base @rest }
    finally {
        if ($had) { $env:__PYVENV_LAUNCHER__ = $prev } else { Remove-Item Env:__PYVENV_LAUNCHER__ -ErrorAction SilentlyContinue }
    }
}

# THE WATCHER (header): $null when the base interpreter with __PYVENV_LAUNCHER__ IS this venv
# (sys.prefix = the venv dir, sys.executable = its python.exe), else why not. It clears the
# launcher-only marker on agreement and writes it on disagreement, so Invoke-LockedPython fails
# closed to the launcher. No base interpreter is a reason too, but needs no marker: Invoke-LockedPython
# already uses the launcher then.
function Test-LockedPythonBypass([string]$Py) {
    # local to this function: under a caller's 'Stop', 5.1 turns the probe's stderr (2>&1) into a
    # terminating NativeCommandError instead of a line to report
    $ErrorActionPreference = 'Continue'
    $venv =Split-Path -Parent (Split-Path -Parent $Py)
    $marker = Join-Path $venv 'launcher-only'
    $base = Get-LockedBasePython $Py -IgnoreMarker
    if (-not $base) { return "no base interpreter from $venv\pyvenv.cfg 'home' -- the launcher runs every call (two processes)" }
    $had = Test-Path Env:__PYVENV_LAUNCHER__
    $prev = $env:__PYVENV_LAUNCHER__
    $env:__PYVENV_LAUNCHER__ = $Py
    # (python's quotes are SINGLE: 5.1 strips a double quote inside a native argument)
    # SENTINEL lines, read by prefix: a startup warning on stderr (a .pth, sitecustomize) must not
    # shift a positional read and close the bypass for nothing (reviewer 1057).
    try {
        $all = @(& $base -c 'import sys; print(''PYPROBE prefix='' + sys.prefix); print(''PYPROBE exe='' + sys.executable)' 2>&1 | ForEach-Object { "$_".Trim() })
        $rc = $LASTEXITCODE
    } finally {
        if ($had) { $env:__PYVENV_LAUNCHER__ = $prev } else { Remove-Item Env:__PYVENV_LAUNCHER__ -ErrorAction SilentlyContinue }
    }
    $got = @{}
    foreach ($l in $all) { if ($l -match '^PYPROBE (prefix|exe)=(.*)$') { $got[$Matches[1]] = $Matches[2] } }
    $want = @([IO.Path]::GetFullPath($venv), [IO.Path]::GetFullPath($Py))
    $why = $null
    if ($rc -ne 0) { $why = "the probe exited $rc ($(@($all)[-1]))" }
    elseif ($got['prefix'] -ne $want[0] -or $got['exe'] -ne $want[1]) {
        $why = "$base with __PYVENV_LAUNCHER__ ran as prefix '$($got['prefix'])', executable '$($got['exe'])', not this venv"
    }
    if ($why) {
        [IO.File]::WriteAllText($marker, "$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')) $why`r`n")
        return "$why -- every call goes back through the launcher (two processes) until a probe agrees"
    }
    if (Test-Path -LiteralPath $marker) { Remove-Item -LiteralPath $marker -Force }
    return $null
}

# <Project>\.venv's interpreter, or $null. No exit: the caller decides what a missing venv means.
# -Project defaults to the CALLING script's directory ($MyInvocation.PSScriptRoot), never this
# file's: this file lives in the kit, the venv in the consumer.
function Get-LockedPython {
    param([string]$Project = $MyInvocation.PSScriptRoot)
    $venvPy = Join-Path $Project '.venv\Scripts\python.exe'
    if (Test-Path -LiteralPath $venvPy) { return $venvPy }
    return $null
}

function Resolve-LockedPython {
    param(
        [Parameter(Mandatory)][string]$Script,
        [Parameter(Mandatory)][string]$Unchecked,
        [string]$Project = $MyInvocation.PSScriptRoot
    )
    if (-not (Test-Path $Script)) {
        Write-Output "missing $Script -- nothing to run"
        exit 2
    }
    $py = Get-LockedPython -Project $Project
    if (-not $py) {
        Write-Output ("no locked interpreter at $(Join-Path $Project '.venv') -- $Unchecked. " +
            "checkout-sync builds it (its status file says why it has not); by hand: " +
            "uv sync --locked --project $Project")
        exit 2
    }
    return $py
}

# FOR HAND-RUN ONE-SHOTS (a register script), never the scheduled runs: make <Project>\.venv match
# <Project>\uv.lock NOW, or say why not. checkout-sync syncs it on its schedule, AFTER its own
# fast-forward; a session that fast-forwards the checkout by hand and runs a registrar in the same
# minute otherwise runs the new code on the OLD venv. -CheckOnly is `uv sync --locked --check`: it
# changes nothing, for callers that promise to change nothing. Returns $null when in step, else
# the reason (one line); the caller decides the exit. Needs _native.ps1 (Invoke-NativeBounded).
# A sync that CHANGED the venv prints uv's +/-/~ lines (the venv every task runs is shared, so
# what moved it must be on the console that moved it) and re-runs Test-LockedPythonBypass, as
# checkout-sync does after its own sync. Bounded (300 s: a moved lock can fetch git sources).
# -Project defaults to the calling script's directory; -Uv exists for the selftest's fake uv.
function Sync-LockedPython {
    param([switch]$CheckOnly, [ValidateRange(1, 600)][int]$TimeoutSeconds = 300,
          [string]$Uv, [string]$Project = $MyInvocation.PSScriptRoot)
    if (-not $Uv) { $Uv = Get-Command uv -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source }
    if (-not $Uv -or -not (Test-Path -LiteralPath $Uv)) { return "no uv on PATH: cannot tell whether $Project\.venv matches its uv.lock" }
    $uvArgs = @('sync', '--locked', '--project', $Project)
    if ($CheckOnly) { $uvArgs += '--check' }
    $r = Invoke-NativeBounded -FilePath $Uv -ArgumentList $uvArgs -TimeoutSeconds $TimeoutSeconds
    if ($r.TimedOut) { return "the venv sync (uv) did not finish in ${TimeoutSeconds}s (killed)" }
    if ($null -eq $r.Rc) { return "uv could not be started: $(@($r.All | Where-Object { "$_".Trim() })[-1])" }
    if ($r.Rc -ne 0) {
        $what = if ($CheckOnly) { "$Project\.venv is not its uv.lock (uv sync --locked --check)" } else { 'uv sync --locked failed' }
        return "$what, rc $($r.Rc): $(@($r.All | Where-Object { "$_".Trim() })[-1])"
    }
    $changes = @($r.All | Where-Object { "$_" -match '^\s*[-+~] \S' } | ForEach-Object { "$_".Trim() })
    if ($changes) {
        Write-Host "       $Project\.venv synced to its uv.lock ($($changes.Count) change(s)): $($changes -join ', ')"
        $venvPy = Join-Path $Project '.venv\Scripts\python.exe'
        if (Test-Path -LiteralPath $venvPy) {
            $bypass = Test-LockedPythonBypass $venvPy
            if ($bypass) { Write-Host "       one-process probe: $bypass" }
        }
    }
    return $null
}
