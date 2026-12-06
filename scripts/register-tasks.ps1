# register-tasks.ps1 -- every task a consumer schedules, from ONE values file.
#
# A consumer used to carry one register-<x>-task.ps1 per task: the same kit load line, a few
# Join-Paths and one Invoke-TaskRegistrar call, copied per task. The CALL is the logic and lives
# here; what differs per task is VALUES, and values are config. This reads them from a JSON file
# and hands each row to _registrar.ps1's Invoke-TaskRegistrar unchanged.
#
# THE VALUES FILE:
#   {
#     "root":     "..",                       repo root, relative to this file (default "..")
#     "kit_pin":  ".github/kit.ref",          the consumer's kit pin, relative to root (optional):
#                                             a python_script row's run is refused off it
#     "tasks": [ { "task_name": "x-daily", "at": "06:20", "logon_delay": "PT50M", ... } ]
#   }
#   A row's keys are Invoke-TaskRegistrar's parameters in snake_case (task_name, payload,
#   payload_args, python_script, python_args, python_unchecked, python_project, requires, at,
#   logon_delay, days_of_week, repetition, time_limit_minutes, priority, unwatched, description,
#   status_file, test_run) plus `preflight_selftest`: scripts whose selftest must pass before the
#   task is (re)registered -- a .ps1 runs `-SelfTest` under Windows PowerShell, anything else is
#   python run `--selftest` in the row's python_project venv (default {root}\scripts). An UNKNOWN key is a
#   refusal, never ignored: a misspelt "repitition" would otherwise register a daily task.
#   String values may use two tokens and no others: {root} (the repo root) and {kit} (this
#   kit's scripts directory).
#
# USAGE:
#   register-tasks.ps1 -Values <file>                     register or update every row
#   register-tasks.ps1 -Values <file> -Task a,b           only those rows (a,b works under -File too)
#   register-tasks.ps1 -Values <file> -Check              -Check every row (exit 1 if any drifted)
#   register-tasks.ps1 -Values <file> -Remove -Task a     unregister
#   register-tasks.ps1 -Values <file> -List               the row names, one per line
#   register-tasks.ps1 -SelfTest
#
# EACH ROW RUNS IN ITS OWN PROCESS when more than one is selected: Invoke-TaskRegistrar ends with
# `exit`, so in-process it would end the loop at the first row. The exit is the WORST row's
# (2 could not, 1 drift/refused, 0 ok) and every row is attempted -- one task that needs an
# elevated prompt must not leave the other thirty unregistered.
[CmdletBinding()]
param(
    [string]$Values,
    [string[]]$Task = @(),
    [switch]$Check,
    [switch]$Remove,
    [switch]$List,
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'

$script:RowKeys = [ordered]@{
    task_name = 'TaskName'; payload = 'Payload'; payload_args = 'PayloadArgs'
    python_script = 'PythonScript'; python_args = 'PythonArgs'; python_unchecked = 'PythonUnchecked'
    python_project = 'PythonProject'; requires = 'Requires'; at = 'At'; logon_delay = 'LogonDelay'
    days_of_week = 'DaysOfWeek'; repetition = 'Repetition'; time_limit_minutes = 'TimeLimitMinutes'
    priority = 'Priority'; unwatched = 'Unwatched'; description = 'Description'
    status_file = 'StatusFile'; test_run = 'TestRun'; preflight_selftest = $null
}

function Expand-TaskToken([string]$Text, [string]$Root, [string]$Kit) {
    # {root} and {kit} only; any other {word} is a refusal (a typo would bake a literal brace path)
    $out = $Text.Replace('{root}', $Root).Replace('{kit}', $Kit)
    if ($out -match '\{[A-Za-z_]+\}') { throw "unknown token $($Matches[0]) in '$Text' (only {root} and {kit})" }
    return $out
}

function ConvertTo-RegistrarArgs($Row, [string]$Root, [string]$Kit, [string]$PinFile) {
    # One values row -> the splat for Invoke-TaskRegistrar, plus the preflight script list.
    # Pure: no registration, no disk read beyond the strings it is handed.
    $splat = @{}
    $pre = @()
    foreach ($p in $Row.PSObject.Properties) {
        if ($p.Name -like '_*') { continue }   # _doc / _why notes
        if (-not $script:RowKeys.Contains($p.Name)) { throw "row '$($Row.task_name)': unknown key '$($p.Name)'" }
        $v = $p.Value
        if ($v -is [string]) { $v = Expand-TaskToken $v $Root $Kit }
        elseif ($v -is [array] -or $v -is [object[]]) { $v = @($v | ForEach-Object { if ($_ -is [string]) { Expand-TaskToken $_ $Root $Kit } else { $_ } }) }
        if ($p.Name -eq 'preflight_selftest') { $pre = @($v); continue }
        $name = $script:RowKeys[$p.Name]
        if ($name -eq 'TestRun') { if ($v) { $splat[$name] = [switch]$true } ; continue }
        if ($name -in 'PayloadArgs', 'PythonArgs', 'Requires') { $splat[$name] = [string[]]@($v) }
        elseif ($v -is [array]) { throw "row '$($Row.task_name)': '$($p.Name)' takes one value, not a list" }
        else { $splat[$name] = $v }
    }
    if (-not $splat.ContainsKey('TaskName')) { throw 'a row has no task_name' }
    if ($splat.ContainsKey('PythonScript') -and $PinFile -and -not $splat.ContainsKey('KitPinFile')) { $splat['KitPinFile'] = $PinFile }
    return [pscustomobject]@{ Splat = $splat; Preflight = $pre }
}

# The arguments one row's child process gets: every mode flag the parent was given, never fewer.
# (A -Remove that was not passed down re-REGISTERED the rows it was asked to remove -- review, K4b.)
function Get-RowChildArgs([string]$Script, [string]$ValuesPath, [string]$Name, [bool]$Check, [bool]$Remove) {
    $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script, '-Values', $ValuesPath, '-Task', $Name)
    if ($Check) { $a += '-Check' }
    if ($Remove) { $a += '-Remove' }
    return , $a
}

# The run's exit from its rows': the worst of 0/1/2, and ANY other code -- a crash's NTSTATUS, a
# Ctrl+C's negative -1073741510 -- is 2 ("could not"), never smaller than a clean row's 0.
function Get-WorstExit([int[]]$Codes) {
    $worst = 0
    foreach ($c in $Codes) {
        $c2 = if ($c -ge 0 -and $c -le 2) { $c } else { 2 }
        if ($c2 -gt $worst) { $worst = $c2 }
    }
    return $worst
}

function Read-TaskValues([string]$Path, [string]$Kit) {
    $full = [IO.Path]::GetFullPath($Path)
    $doc = Get-Content -LiteralPath $full -Raw -ErrorAction Stop | ConvertFrom-Json
    $rel = if ($doc.root) { [string]$doc.root } else { '..' }
    if (-not [IO.Path]::IsPathRooted($rel)) { $rel = Join-Path (Split-Path -Parent $full) $rel }
    $root = [IO.Path]::GetFullPath($rel).TrimEnd('\', '/')
    $pin = if ($doc.kit_pin) { [IO.Path]::GetFullPath((Join-Path $root ([string]$doc.kit_pin))) } else { '' }
    $rows = @($doc.tasks)
    if (-not $rows.Count) { throw "$Path has no tasks" }
    $names = @($rows | ForEach-Object { [string]$_.task_name })
    $dup = @($names | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name)
    if ($dup.Count) { throw "$Path names a task twice: $($dup -join ', ')" }
    return [pscustomobject]@{ Root = $root; Pin = $pin; Rows = $rows; Names = $names }
}

if ($SelfTest) {
    $fails = @(); $n = 0
    function T($label, $got, $want) { $script:n++; if ("$got" -ne "$want") { $script:fails += "$label -> '$got' (want '$want')" } }
    $kit = 'C:\k\scripts'; $root = 'C:\r'
    $row = [pscustomobject]@{ task_name = 'a-daily'; python_script = '{root}\scripts\a.py'; python_args = @('--x', '{root}\c.json')
        python_unchecked = 'a unmeasured'; python_project = '{root}\scripts'; at = '06:20'; logon_delay = 'PT50M'
        time_limit_minutes = 20; priority = 6; test_run = $true; preflight_selftest = @('{root}\scripts\a.py')
        unwatched = 'u'; description = 'd'; _why = 'notes are skipped' }
    $r = ConvertTo-RegistrarArgs $row $root $kit 'C:\r\.github\kit.ref'
    T 'python script expanded' $r.Splat.PythonScript 'C:\r\scripts\a.py'
    T 'args expanded, order kept' ($r.Splat.PythonArgs -join '|') '--x|C:\r\c.json'
    T 'test_run is a switch' ($r.Splat.TestRun -is [switch]) 'True'
    T 'pin handed to a python row' $r.Splat.KitPinFile 'C:\r\.github\kit.ref'
    T 'preflight list expanded' ($r.Preflight -join '|') 'C:\r\scripts\a.py'
    T 'a note key is not a parameter' $r.Splat.ContainsKey('_why') 'False'
    T 'preflight is not a parameter' $r.Splat.ContainsKey('preflight_selftest') 'False'
    $pay = ConvertTo-RegistrarArgs ([pscustomobject]@{ task_name = 'p'; payload = '{kit}\x.ps1'; payload_args = @('-Quiet') ; test_run = $false }) $root $kit 'C:\r\pin'
    T 'kit token' $pay.Splat.Payload 'C:\k\scripts\x.ps1'
    T 'test_run false is absent' $pay.Splat.ContainsKey('TestRun') 'False'
    T 'no pin on a payload row' $pay.Splat.ContainsKey('KitPinFile') 'False'
    T 'one arg stays an array' ($pay.Splat.PayloadArgs -is [array]) 'True'
    $e = try { ConvertTo-RegistrarArgs ([pscustomobject]@{ task_name = 'm'; repitition = 'PT1H' }) $root $kit ''; 'none' } catch { $_.Exception.Message }
    T 'misspelt key refused' $e "row 'm': unknown key 'repitition'"
    $e = try { Expand-TaskToken '{repo}\x' $root $kit; 'none' } catch { $_.Exception.Message }
    T 'unknown token refused' $e "unknown token {repo} in '{repo}\x' (only {root} and {kit})"
    $e = try { ConvertTo-RegistrarArgs ([pscustomobject]@{ at = '01:00' }) $root $kit ''; 'none' } catch { $_.Exception.Message }
    T 'no task_name refused' $e 'a row has no task_name'
    $e = try { ConvertTo-RegistrarArgs ([pscustomobject]@{ task_name = 'w'; days_of_week = @('Monday', 'Friday') }) $root $kit ''; 'none' } catch { $_.Exception.Message }
    T 'a list for a one-value key refused' $e "row 'w': 'days_of_week' takes one value, not a list"
    # the child's flags: every mode the parent had, -Remove included
    T 'child gets -Remove' ((Get-RowChildArgs 's.ps1' 'v.json' 'a' $false $true) -join ' ') '-NoProfile -ExecutionPolicy Bypass -File s.ps1 -Values v.json -Task a -Remove'
    T 'child gets -Check' ((Get-RowChildArgs 's.ps1' 'v.json' 'a' $true $false) -join ' ') '-NoProfile -ExecutionPolicy Bypass -File s.ps1 -Values v.json -Task a -Check'
    T 'child registers with neither' ((Get-RowChildArgs 's.ps1' 'v.json' 'a b' $false $false)[-1]) 'a b'
    # the run's exit: worst row, and a crash code is 2 whatever its sign
    T 'all clean' (Get-WorstExit @(0, 0)) 0
    T 'drift wins over clean' (Get-WorstExit @(0, 1, 0)) 1
    T 'could-not wins' (Get-WorstExit @(1, 2)) 2
    T 'a negative crash code is 2' (Get-WorstExit @(0, -1073741510)) 2
    T 'an access-violation code is 2' (Get-WorstExit @(0, -1073741819)) 2
    T 'an unknown positive code is 2' (Get-WorstExit @(0, 5)) 2
    # every row key maps to a REAL Invoke-TaskRegistrar parameter (a rename there must fail here)
    . (Join-Path $PSScriptRoot '_registrar.ps1')
    $params = (Get-Command Invoke-TaskRegistrar).Parameters.Keys
    $missing = @($script:RowKeys.Values | Where-Object { $_ -and $_ -notin $params })
    T 'every key is a registrar parameter' ($missing -join ',') ''
    # the values file: duplicates refused, root resolved against the file, pin against root
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("rt-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $tmp 'scripts') -Force | Out-Null
    try {
        $f = Join-Path $tmp 'scripts\tasks.json'
        Set-Content -LiteralPath $f -Encoding ASCII -Value '{"kit_pin": ".github/kit.ref", "tasks": [{"task_name": "a"}, {"task_name": "b"}]}'
        $v = Read-TaskValues $f $kit
        T 'root defaults to the parent' $v.Root $tmp.TrimEnd('\')
        T 'pin against root' $v.Pin (Join-Path $tmp '.github\kit.ref')
        T 'names in order' ($v.Names -join ',') 'a,b'
        Set-Content -LiteralPath $f -Encoding ASCII -Value ('{"root": "' + $tmp.Replace('\', '\\') + '\\scripts", "tasks": [{"task_name": "a"}]}')
        T 'an absolute root is taken as is' (Read-TaskValues $f $kit).Root (Join-Path $tmp 'scripts')
        Set-Content -LiteralPath $f -Encoding ASCII -Value '{"tasks": [{"task_name": "a"}, {"task_name": "a"}]}'
        $e = try { Read-TaskValues $f $kit; 'none' } catch { $_.Exception.Message }
        T 'duplicate task refused' ($e -like '*names a task twice: a') 'True'
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force }
    if ($fails.Count) { $fails | ForEach-Object { [Console]::Error.WriteLine("FAIL $_") }; exit 1 }
    Write-Output "register-tasks: selftest OK ($n cases)"
    exit 0
}

if (-not $Values) { [Console]::Error.WriteLine('register-tasks: needs -Values <file> (or -SelfTest)'); exit 2 }
# resolved against PowerShell's location (not the process's, which GetFullPath would use), once,
# so every child reads the SAME file
$Values = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Values)
# -Task a,b arrives as ONE string under `powershell -File`: split it here
$Task = @($Task | ForEach-Object { "$_" -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
try { $vals = Read-TaskValues $Values $PSScriptRoot } catch { [Console]::Error.WriteLine("register-tasks: cannot read $Values ($($_.Exception.Message)) - nothing was registered"); exit 2 }
if ($List) { $vals.Names; exit 0 }
$unknown = @($Task | Where-Object { $_ -notin $vals.Names })
if ($unknown.Count) { [Console]::Error.WriteLine("register-tasks: no row named $($unknown -join ', ') in $Values"); exit 2 }
$selected = @(if ($Task.Count) { $Task } else { $vals.Names })   # @() outside: an if's output unrolls one name to a string
if ($Remove -and -not $Task.Count) { [Console]::Error.WriteLine('register-tasks: -Remove needs -Task (never every task by default)'); exit 2 }

if ($selected.Count -gt 1) {
    # one process per row: Invoke-TaskRegistrar exits, and one row must not stop the rest
    $codes = @()
    $ps = (Get-Process -Id $PID).Path
    foreach ($name in $selected) {
        $a = Get-RowChildArgs $PSCommandPath $Values $name $Check.IsPresent $Remove.IsPresent
        & $ps @a
        $rc = $LASTEXITCODE
        if ($rc -ne 0) { Write-Output "register-tasks: $name exited $rc" }
        $codes += $rc
    }
    $worst = Get-WorstExit $codes
    Write-Output "register-tasks: $($selected.Count) row(s), worst exit $worst"
    exit $worst
}

$row = @($vals.Rows | Where-Object { [string]$_.task_name -eq $selected[0] })[0]
try { $conv = ConvertTo-RegistrarArgs $row $vals.Root $PSScriptRoot $vals.Pin } catch { [Console]::Error.WriteLine("register-tasks: $($_.Exception.Message) - nothing was registered"); exit 2 }
try { . (Join-Path $PSScriptRoot '_registrar.ps1') } catch { [Console]::Error.WriteLine("cannot load _registrar.ps1: $($_.Exception.Message) - nothing was registered"); exit 2 }
$splat = $conv.Splat
if ($conv.Preflight.Count) {
    $project = if ($splat.PythonProject) { $splat.PythonProject } else { Join-Path $vals.Root 'scripts' }
    $scripts = $conv.Preflight
    $kitDir = $PSScriptRoot   # captured: inside the closure $PSScriptRoot is not this file's
    $splat['Preflight'] = {
        # a .ps1 proves itself with -SelfTest under this host; anything else is a python script,
        # run with the row's locked venv (never PATH python: the task will not run that one)
        $py = $null
        foreach ($s in $scripts) {
            if ($s -like '*.ps1') {
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $s -SelfTest
            } else {
                if (-not $py) {
                    . (Join-Path $kitDir '_pyshim.ps1')
                    $py = Get-LockedPython -Project $project
                    if (-not $py) { [Console]::Error.WriteLine("no locked interpreter at $project\.venv -- refusing to schedule a detector that cannot start"); exit 2 }
                }
                & $py $s --selftest
            }
            # stderr, not Write-Error: the closure carries EAP 'Stop', so Write-Error would THROW (exit 1,
            # the drift code) before this exit 2 ran
            if ($LASTEXITCODE -ne 0) { [Console]::Error.WriteLine("$s selftest failed -- refusing to schedule a task whose rules do not hold"); exit 2 }
        }
    }.GetNewClosure()
}
Invoke-TaskRegistrar @splat -Check:$Check -Remove:$Remove
