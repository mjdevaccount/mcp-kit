# run-hidden-watch.ps1 -- the watchdog half of run-hidden.vbs. Never run by hand.
#
# run-hidden.vbs starts this (hidden, through WshShell.Run so it breaks away from the task's job
# exactly as the payload does) before it runs the payload. This process waits on the LAUNCHER.
# Two endings:
#   * the launcher wrote this run's final record before it exited: the payload finished, nothing
#     is touched, this exits.
#   * the launcher died without one (the task's ExecutionTimeLimit, End-Task, a logoff): every
#     process of the payload tree is terminated, the run record says "killed", and
#     ~/.claude/task-runs/kills.jsonl gains the audit row.
#
# NOTHING ON THE WAIT OR KILL PATH CAN HANG (2026-12-03). The first watchdog was VBScript polling
# WMI every 3 s; in one of five real limit-kills (a throwaway PT1M task) a WMI query never
# returned, the watchdog sat inside it past the launcher's death, and the payload ran on. So:
#   * liveness is a KERNEL WAIT on the launcher's process handle (Process.WaitForExit) -- no
#     polling, no WMI. The handle is OPENED ONCE AND HELD (`$launcher.Handle`): on .NET Framework
#     WaitForExit(ms) otherwise reopens by pid on every call, and a launcher that died between two
#     waits could hand its pid to a stranger the watchdog would then wait on. A held handle also
#     keeps the pid from being reused at all, so the root of the tree cannot change identity;
#   * the tree is learned by a WMI snapshot that runs on a SEPARATE runspace with a timeout; a
#     snapshot that hangs is abandoned and the next one starts -- the main thread never waits on it;
#   * the kill takes each member by its OWN PROCESS HANDLE (Get-Process, then Kill() on that
#     handle -- no WMI, and no `taskkill /T`, which walks parent pids by number and would bring the
#     reused-pid bug below back at kill time). The handle is taken first and the member's StartTime
#     read through it, so the process checked is the process killed. Every member is asked again
#     after the kill; one still alive is named (`survivors`, outcome kill-failed).
# PIDS ARE REUSED, SO A PARENT IS AN IDENTITY, NOT A NUMBER (review 2026-12-03): a payload child
# (git, ssh) exits, Windows hands its pid to a stranger, and the stranger's children name that pid
# as their parent. A process joins the tree when its parent pid is the root, or a known member and
# it was created inside that member's LIFETIME: no earlier than the member, and -- when the pid now
# belongs to a different process -- before that process (the member was dead by then).
# OUTCOMES THE AUDIT READS (task-registry-audit Get-RunRecordIssues): killed; kill-failed (a member
# outlived its kill); tree-unknown (the launcher died and no LIVE member was found to kill -- none
# ever named, WMI hung for the whole run being the known cause, or all already gone; this
# watchdog stopped nothing, and the payload may have run on).
# Residuals the record cannot name: a member spawned after the LAST kill round's snapshot; a
# member whose handle cannot be opened (higher integrity) reads as gone; a member whose pid is reused by a stranger that spawns a child
# and dies again, all between two snapshots (that child reads as an orphan of the member); an
# orphan whose parent was never snapshotted (`cmd /c start x`, parent gone within one poll)
# escapes while the record reads killed.
# ARMING NEVER FAILS SILENT (2026-12-06). The launcher lookup is a WMI call on this thread, and
# every way it could fail was a bare `exit 0`: no arming file, no log line. cloudrun-schedule-daily
# on 2026-12-05 (a workstation so loaded that fifteen tasks hit their limits that afternoon, and
# wscript took 64 s to write its first record) ran with NO watchdog: the 10-minute limit killed
# the launcher, the payload ran on ~66 minutes, and nothing could say which exit was taken. So the
# lookup is RETRIED for -ArmTimeoutSeconds (one 20 s WMI timeout under load is not a verdict), and
# every exit that leaves the run unwatched appends `did not arm - <why>` with this run's nonce to
# watch-errors.log, which task-registry-audit reads against the run record.
[CmdletBinding()]
param(
    [string]$Nonce,
    [string]$Payload,
    # the run's name (run-hidden.vbs /run:<name>); default the payload's base name
    [string]$Run,
    [int]$PollSeconds = 4,
    [int]$SnapshotTimeoutSeconds = 20,
    # how long the launcher lookup is retried before this run is left unwatched (and says so)
    [int]$ArmTimeoutSeconds = 120,
    # the tree rule on a synthetic process table (run-hidden-selftest.ps1 case 5); touches nothing
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'

# -- THE TREE RULE: grows $known ("pid" -> CreationDate) from one process table, in place --------
# Text, not a closure: the snapshot runs it on its own runspace (a scriptblock invoked across
# runspaces marshals back to this one, which sits in WaitForExit), and -SelfTest runs the same text.
$growTree = {
    param($all, $root, $rootBorn, $self, $known)
    $now = @{}
    foreach ($p in $all) { $now["$($p.ProcessId)"] = $p.CreationDate }
    # parent pid -> @(earliest, latest-exclusive) creation time of a child of THAT process. The
    # root (its handle is held, so its pid cannot be reused) with a second of slack: StartTime and
    # CreationDate are two reads. A known member's window opens at its birth and, when its pid now
    # names a DIFFERENT process, closes at that process's birth (the member was dead by then).
    $open = [datetime]::MaxValue
    # the whole grow runs under the table's lock: an abandoned snapshot may still be writing while
    # the main thread enumerates the keys (Synchronized locks single calls, not an enumeration)
    [Threading.Monitor]::Enter($known.SyncRoot)
    try {
        $parents = @{ "$root" = @($rootBorn.AddSeconds(-1), $open) }
        foreach ($k in @($known.Keys)) {
            $hi = if ($now.ContainsKey("$k") -and $now["$k"] -ne $known[$k]) { $now["$k"] } else { $open }
            $parents["$k"] = @($known[$k], $hi)
        }
        do {
            $grew = $false
            foreach ($p in $all) {
                $id = "$($p.ProcessId)"; $pp = "$($p.ParentProcessId)"
                if ($id -ne "$self" -and -not $known.ContainsKey($id) -and $parents.ContainsKey($pp) -and
                    $p.CreationDate -ge $parents[$pp][0] -and $p.CreationDate -lt $parents[$pp][1]) {
                    $known[$id] = $p.CreationDate; $parents[$id] = @($p.CreationDate, $open); $grew = $true
                }
            }
        } while ($grew)
    } finally { [Threading.Monitor]::Exit($known.SyncRoot) }
}

if ($SelfTest) {
    $t0 = [datetime]'2026-12-03T00:00:00'
    $P = { param($id, $pp, $sec) [pscustomobject]@{ ProcessId = $id; ParentProcessId = $pp; CreationDate = $t0.AddSeconds($sec) } }
    $grow = [scriptblock]::Create([string]$growTree)
    $bad = @()
    $case = {
        param($name, $all, $knownIn, $want)
        $k = @{}; foreach ($e in $knownIn.GetEnumerator()) { $k[$e.Key] = $t0.AddSeconds($e.Value) }
        & $grow $all 100 $t0 7 $k
        $got = (@($k.Keys) | Sort-Object { [int]$_ }) -join ','
        if ($got -ne $want) { $script:bad += "$name`: known $got, want $want" }
    }
    # a dead member's pid (300) REUSED by a stranger: the stranger's child is no member
    & $case 'reused-pid' @((& $P 200 100 1), (& $P 300 999 10), (& $P 400 300 11)) @{ '300' = 2 } '200,300'
    # the same member GONE (pid free): its orphan is still a member
    & $case 'orphan-of-dead-member' @((& $P 200 100 1), (& $P 400 300 3)) @{ '300' = 2 } '200,300,400'
    # the member alive and the same process: its child is a member
    & $case 'child-of-live-member' @((& $P 200 100 1), (& $P 300 200 2), (& $P 400 300 3)) @{ '300' = 2 } '200,300,400'
    # a "child" created BEFORE its parent cannot be its child (the pid's earlier holder had it)
    # member 300 spawned 400, died, and a stranger took pid 300 before any snapshot saw 400: 400
    # was born inside 300's lifetime, so it is still a member (the stranger's child is not)
    & $case 'orphan-before-reuse' @((& $P 200 100 1), (& $P 300 999 5), (& $P 400 300 3), (& $P 401 300 6)) @{ '300' = 2 } '200,300,400'
    & $case 'child-older-than-parent' @((& $P 200 100 1), (& $P 400 300 3)) @{ '300' = 5 } '200,300'
    & $case 'older-than-root' @((& $P 500 100 -5), (& $P 200 100 1)) @{} '200'
    # the watchdog itself (pid 7) is never a member, nor anything below it
    & $case 'self-excluded' @((& $P 7 100 1), (& $P 8 7 2), (& $P 200 100 1)) @{} '200'
    if ($bad) { $bad | ForEach-Object { Write-Output "  FAIL tree: $_" }; exit 1 }
    Write-Output '  ok   tree rule: 7 synthetic tables (reused pid, orphan, live parent, orphan before reuse, older child, pre-root, self)'
    exit 0
}
if (-not $Nonce -or -not $Payload) { [Console]::Error.WriteLine('run-hidden-watch: -Nonce and -Payload are required'); exit 2 }

$runs   = Join-Path $env:USERPROFILE '.claude\task-runs'
# A watchdog that dies on an error must leave a mark: it runs hidden, so nobody sees its stderr,
# and a payload it failed to stop is otherwise indistinguishable from one it never had to.
# The log line names the NONCE, which task-registry-audit matches against the run record; and the
# arming file goes, so a launcher that outlives this crash records watched=false, not a guard
# that had died.
trap {
    try {
        [IO.File]::AppendAllText((Join-Path $runs 'watch-errors.log'),
            ('{0:o} {1} nonce={2} at line {3}: {4}' -f [DateTime]::UtcNow, $Payload, $Nonce, $_.InvocationInfo.ScriptLineNumber, $_.Exception.Message) + "`r`n")
    } catch { }
    if ($armed) { Remove-Item -LiteralPath $armed -Force -ErrorAction SilentlyContinue }
    exit 3
}
$base   = if ($Run) { $Run } else { [IO.Path]::GetFileNameWithoutExtension($Payload) }
$record = Join-Path $runs "$base.json"
# The launcher reads this file's existence as "this run was watched".
$armed  = Join-Path $runs "$base.$Nonce.watch"

# The process object holds its OWN handle (read .Handle first), so its StartTime and a later
# Kill() are both about this process even if the pid is reused in between.
function Get-SameProcess([int]$procId, [datetime]$born) {
    $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if (-not $p) { return $null }
    try { $null = $p.Handle } catch { return $null }   # gone, or not ours to open
    if ([math]::Abs(($p.StartTime - $born).TotalSeconds) -lt 1) { return $p }
    return $null
}

# A run this watchdog leaves unwatched says why, in the log the audit reads by nonce. The launcher
# then records watched=false as before; this line is what names the cause.
function Exit-NotArmed([string]$why) {
    try {
        [IO.File]::AppendAllText((Join-Path $runs 'watch-errors.log'),
            ('{0:o} {1} nonce={2} at line {3}: did not arm - {4}' -f [DateTime]::UtcNow, $Payload, $Nonce, $MyInvocation.ScriptLineNumber, $why) + "`r`n")
    } catch { }
    exit 0
}

# -- who is the launcher: this process's parent, a wscript started before this one --------------
# The WMI read is RETRIED: under load one OperationTimeoutSec is not a verdict, and the launcher
# is alive (waiting on the payload) for the whole window, so arming late still guards the run.
$armBy = [DateTime]::UtcNow.AddSeconds($ArmTimeoutSeconds)
$parentId = $null; $tries = 0
while ($null -eq $parentId) {
    $tries++
    try {
        $me = Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -OperationTimeoutSec $SnapshotTimeoutSeconds
        $parentId = [int]$me.ParentProcessId
    } catch {
        if ([DateTime]::UtcNow -ge $armBy) {
            Exit-NotArmed "own-process WMI lookup failed $tries time(s) in ${ArmTimeoutSeconds}s: $($_.Exception.Message)"
        }
        Start-Sleep -Seconds 2
    }
}
# pid 0 is what `[int]$null` gives for a WMI answer with no object: no parent was named at all
if ($parentId -le 0) { Exit-NotArmed "WMI named no parent for this watchdog (pid $PID)" }
# Every read of the launcher is inside the try: one that exits between two reads throws, and that
# is "gone before this watchdog armed", not a crash for the trap to log.
$launcherName = $null
try {
    $launcher = [Diagnostics.Process]::GetProcessById($parentId)
    $null = $launcher.Handle          # held for the run: WaitForExit never reopens by pid
    $launcherBorn = $launcher.StartTime
    $launcherName = $launcher.ProcessName
} catch { Exit-NotArmed "launcher pid $parentId is gone or cannot be opened (it died before this watchdog armed): $($_.Exception.Message)" }
if ($launcherName -ne 'wscript') { Exit-NotArmed "parent pid $parentId is $launcherName, not the wscript launcher" }
if ($launcherBorn -gt (Get-Process -Id $PID).StartTime) {
    Exit-NotArmed "parent pid $parentId was born after this watchdog: the launcher died and its pid was reused"
}
$launcherId = $launcher.Id
$self = $PID

try { New-Item -ItemType File -Force -Path $armed | Out-Null } catch { Exit-NotArmed "cannot write the arming file ${armed}: $($_.Exception.Message)" }

# -- the snapshot, on its own runspace so a hung WMI call can never hold the main thread ---------
$snapScript = {
    param($root, $rootBorn, $self, $known, $timeout, $growText)
    $all = @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, CreationDate -OperationTimeoutSec $timeout)
    & ([scriptblock]::Create($growText)) $all $root $rootBorn $self $known
}
$known = [hashtable]::Synchronized(@{})   # "pid" -> CreationDate; a dead pid stays (its orphans name it)
$pending = $null                          # @{ ps; handle; started }

function Start-Snapshot {
    $ps = [powershell]::Create()
    $null = $ps.AddScript($snapScript).AddArgument($launcherId).AddArgument($launcherBorn).AddArgument($self).AddArgument($known).AddArgument($SnapshotTimeoutSeconds)
    $null = $ps.AddArgument([string]$growTree)
    @{ ps = $ps; handle = $ps.BeginInvoke(); started = [DateTime]::UtcNow }
}
# Returns $true once the pending snapshot is done (or abandoned) and a new one may start.
function Step-Snapshot([int]$waitMs = 0) {
    if (-not $script:pending) { return $true }
    if ($script:pending.handle.AsyncWaitHandle.WaitOne($waitMs)) {
        try { $script:pending.ps.EndInvoke($script:pending.handle) | Out-Null } catch { }
        $script:pending.ps.Dispose(); $script:pending = $null; return $true
    }
    if (([DateTime]::UtcNow - $script:pending.started).TotalSeconds -gt 3 * $SnapshotTimeoutSeconds) {
        # hung past its own timeout: abandon it (Stop may itself block, so do not wait on it)
        try { $null = $script:pending.ps.BeginStop($null, $null) } catch { }
        $script:pending = $null; return $true
    }
    return $false
}

# -- the wait ------------------------------------------------------------------------------------
$pending = Start-Snapshot
while (-not $launcher.WaitForExit($PollSeconds * 1000)) {
    if (Step-Snapshot) { $pending = Start-Snapshot }
}

function Get-Ended {
    try {
        $r = Get-Content -LiteralPath $record -Raw | ConvertFrom-Json
        return ($r.nonce -eq $Nonce -and $r.outcome -ne 'running')
    } catch { return $false }   # a record that cannot be read is NOT an ending
}

if (Get-Ended) {
    Remove-Item -LiteralPath $armed -Force -ErrorAction SilentlyContinue
    exit 0
}

# -- the launcher was killed: take the tree down -------------------------------------------------
$killedAt = [DateTime]::Now
# one last bounded snapshot: catches what spawned since the last one (orphans still name the dead
# launcher as their parent), and is the only one when the launcher died before any finished
if (-not (Step-Snapshot ($SnapshotTimeoutSeconds * 1000))) { $pending = $null }
$pending = Start-Snapshot
$null = Step-Snapshot ($SnapshotTimeoutSeconds * 1000 + 5000)

# KILL ROUNDS (review 2026-12-03): each round names every member still alive by its own handle,
# kills them OLDEST FIRST (a parent dies before it can spawn more), then snapshots again; a member
# spawned between the snapshot and its parent's death is caught by the next round. Without
# `taskkill /T` this is what stops a census thread's fresh `gh` (90 s timeout) outliving the kill.
# Up to 3 rounds; a round that names nothing new ends it.
function Get-AliveMembers {
    [Threading.Monitor]::Enter($known.SyncRoot)
    try { $ms = @($known.Keys | ForEach-Object { @{ id = [int]$_; born = $known[$_] } }) }
    finally { [Threading.Monitor]::Exit($known.SyncRoot) }
    @($ms | ForEach-Object { $p = Get-SameProcess $_.id $_.born; if ($p) { @{ id = $_.id; born = $_.born; p = $p } } } |
      Sort-Object { $_.born })
}
$alive = @(); $seen = @{}
for ($round = 1; $round -le 3; $round++) {
    $batch = @(Get-AliveMembers | Where-Object { -not $seen.ContainsKey("$($_.id)") })
    if (-not $batch.Count) { break }
    foreach ($m in $batch) { $seen["$($m.id)"] = $true; $alive += $m; try { $m.p.Kill() } catch { } }  # one that exited meanwhile is not an error
    if ($round -lt 3) {
        if (-not (Step-Snapshot ($SnapshotTimeoutSeconds * 1000))) { $pending = $null }
        $pending = Start-Snapshot
        $null = Step-Snapshot ($SnapshotTimeoutSeconds * 1000 + 5000)
    }
}
$alive = @($alive | Sort-Object { $_.id })
$killed = @($alive | ForEach-Object { "$($_.id)" })
# A KILL IS RECORDED AS WHAT DIED, not what was asked: every member is asked again; one still the
# same process is a survivor. And an EMPTY kill is never "killed": the launcher writes its final
# record only after the payload exits, so a launcher that died without one had a live payload --
# no live member found (none ever named, or all already gone by kill time) means this watchdog
# stopped nothing.
Start-Sleep -Milliseconds 500
$survivors = @($alive | Where-Object { Get-SameProcess $_.id $_.born } | ForEach-Object { "$($_.id)" })
$outcome = if (-not $alive.Count) { 'tree-unknown' } elseif ($survivors.Count) { 'kill-failed' } else { 'killed' }

function J($v) { ConvertTo-Json -InputObject $v -Compress }
$utc = { param($t) $t.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
$elapsed = [int][math]::Round(($killedAt - $launcherBorn).TotalSeconds)
try {
    if (-not (Get-Ended)) {
        $body = '{"payload": ' + (J $Payload) + ', "nonce": ' + (J $Nonce) + ', "started_at": ' + (J (& $utc $launcherBorn)) +
                ', "ended_at": ' + (J (& $utc $killedAt)) + ', "elapsed_s": ' + $elapsed + ', "outcome": ' + (J $outcome) + ', "watched": true, "survivors": ' + (J ($survivors -join ',')) + '}'
        [IO.File]::WriteAllText($record, $body + "`r`n")
    }
    $row = '{"payload": ' + (J $Payload) + ', "started_at": ' + (J (& $utc $launcherBorn)) + ', "killed_at": ' + (J (& $utc $killedAt)) +
           ', "elapsed_s": ' + $elapsed + ', "reason": "launcher terminated (ExecutionTimeLimit or End-Task)", "pids": ' + (J ($killed -join ',')) + ', "survivors": ' + (J ($survivors -join ',')) + '}'
    [IO.File]::AppendAllText((Join-Path $runs 'kills.jsonl'), $row + "`r`n")
} catch { }
Remove-Item -LiteralPath $armed -Force -ErrorAction SilentlyContinue
exit 0
