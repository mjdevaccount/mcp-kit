# run-python-task.ps1 -- the ONE scheduled-task payload for a Python detector.
#
# run-hidden.vbs launches `powershell.exe -File <payload> <args>` and nothing else, so a Python
# detector needs a few lines in front of it: find the caller's LOCKED interpreter, run the script,
# pass its exit code through. A consumer used to keep one copy of those lines per detector; this
# file is that shape once, and the task's arguments carry what differed (script, arguments, the
# words for what goes unchecked). _registrar.ps1's -PythonScript writes them.
#
#   run-python-task.ps1 -Script C:\repo\scripts\scan.py -Unchecked 'open issues UNCHECKED, not clean'
#                       [-Project C:\repo\scripts] [-PinFile C:\repo\.github\kit.ref] [script args...]
#
# EXIT CODES PASS THROUGH UNCHANGED -- 0 clean, 1 findings, 2 could not look. Collapsing 2 into 1
# would make "could not authenticate" indistinguishable from a finding, and Task Scheduler's
# LastTaskResult is the only place a silent detector shows up. This file's own refusals are 2.
#
# THE PIN (-PinFile). The consumer pins this kit by a file whose LAST whitespace-separated token is
# a commit sha. When the checkout this file runs from is not that commit, the run is refused with
# exit 2 naming both: a kit that drifted from its pin runs code nobody reviewed for this consumer,
# and that drift is otherwise silent. No -PinFile = no pin check (say so in the registrar).
#
# THE INTERPRETER. -Project is the directory holding the consumer's pyproject and .venv (default:
# the script's own directory). A missing venv is exit 2 naming what went unchecked
# (_pyshim.ps1 Resolve-LockedPython), never the shared system Python.
#
# THE SCRIPT'S ARGUMENTS are everything this file's own parameters do not bind, in order. Nothing
# binds by POSITION (a bare '7' must never become -Project), but PowerShell still binds a
# single-dash word to a parameter it abbreviates (-S is -Script), so a script argument is a
# --long option or a plain value; _registrar.ps1 refuses a single-dash -PythonArgs entry.
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory)][string]$Script,
    [Parameter(Mandatory)][string]$Unchecked,
    [string]$Project,
    [string]$PinFile,
    [Parameter(ValueFromRemainingArguments)][string[]]$ScriptArgs = @()
)

function Stop-Unchecked([string]$why) {
    [Console]::Error.WriteLine("run-python-task: $why - $Unchecked")
    exit 2
}

if (-not (Test-Path -LiteralPath $Script -PathType Leaf)) { Stop-Unchecked "no script at $Script" }
if (-not $Project) { $Project = Split-Path -Parent $Script }

if ($PinFile) {
    $kitRoot = Split-Path -Parent $PSScriptRoot
    $want = ''
    try { $want = (@((Get-Content -LiteralPath $PinFile -Raw -ErrorAction Stop).Trim() -split '\s+'))[-1] } catch { }
    if ($want -notmatch '^[0-9a-f]{40}$') { Stop-Unchecked "pin file $PinFile has no commit sha as its last token" }
    # read from the files (_githead.ps1), never by spawning git: this runs on every task start
    . (Join-Path $PSScriptRoot '_githead.ps1')
    $head = Get-GitHead $kitRoot
    if (-not $head) { Stop-Unchecked "cannot read the kit checkout's HEAD at $kitRoot" }
    if ($head -ne $want) { Stop-Unchecked "kit at $kitRoot is at $head, not the pin $want ($PinFile)" }
}

. (Join-Path $PSScriptRoot '_pyshim.ps1')
$py = Resolve-LockedPython -Script $Script -Unchecked $Unchecked -Project $Project
Invoke-LockedPython $py $Script @ScriptArgs
exit $LASTEXITCODE
