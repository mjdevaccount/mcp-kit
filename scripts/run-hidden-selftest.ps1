# run-hidden-selftest.ps1 -- prove run-hidden.vbs on REAL processes, both directions.
#
# The launcher's watchdog exists because Task Scheduler's ExecutionTimeLimit kills only the
# wscript it started (doc-rot-daily, 2026-12-02: the payload wrote its status 9 s after the kill).
# A watchdog only ever seen killing could be killing for the wrong reason, and one only ever seen
# standing down could be unable to fire, so each case below holds one direction:
#
#   1. a payload that exits on its own: the launcher returns ITS code, records the run, and the
#      watchdog is gone -- nothing waits behind a finished task;
#   2. a payload that leaves a detached child and exits: the child SURVIVES (the watchdog stands
#      down on a normal exit; the launcher never changed what a finished payload may leave);
#   3. the launcher is killed mid-run (what the limit does): the payload AND its grandchild die
#      within seconds, the run record reads "killed", and kills.jsonl gains its audit row;
#   4. (-Scheduler) the same through a REAL task's one-minute ExecutionTimeLimit.
#   1b. a NAMED run (/run:<name>, how one shared payload serves many tasks) records under its
#      name, hands the payload only its own arguments, and a bad name is refused;
#   5. the TREE RULE on synthetic process tables (run-hidden-watch.ps1 -SelfTest): pids are
#      reused, so a stranger holding a dead member's pid -- and its children -- is never killed.
#
# Records go to a scratch USERPROFILE, never the live ~/.claude. Windows only (wscript + WMI).
# Case 4 is opt-in: it registers a throwaway task, and its records land in the live task-runs dir
# (removed again by payload name).
# Exit 0 = every case held, 1 = a case failed, 2 = could not run (not Windows, no wscript).
[CmdletBinding()]
param([switch]$Scheduler)
$ErrorActionPreference = 'Stop'

if (-not $IsWindows -and $PSVersionTable.PSEdition -eq 'Core') { [Console]::Error.WriteLine('run-hidden selftest needs Windows'); exit 2 }
$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
if (-not (Test-Path $wscript)) { [Console]::Error.WriteLine("no $wscript"); exit 2 }

$launcher = Join-Path $PSScriptRoot 'run-hidden.vbs'
$scratch  = Join-Path ([System.IO.Path]::GetTempPath()) ("run-hidden-selftest-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $scratch | Out-Null
$runs = Join-Path $scratch '.claude\task-runs'
$fail = @()
function Check([string]$name, [bool]$ok) {
    if ($ok) { Write-Output "  ok   $name" } else { Write-Output "  FAIL $name"; $script:fail += $name }
}
function Alive([int]$procId) { [bool](Get-Process -Id $procId -ErrorAction SilentlyContinue) }
function Wait-Until([scriptblock]$cond, [int]$seconds) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) { if (& $cond) { return $true }; Start-Sleep -Milliseconds 250 }
    return [bool](& $cond)
}
# Readiness, not a stopwatch: a hidden launcher is wscript -> powershell -> (payload's) powershell,
# each a cold start, and on a busy runner that chain has taken past 20 s (a shared
# sealed Windows runner). So a start-up wait ends on the SIGNAL, or on the launcher exiting (the
# payload is gone and the signal can never come), and its cap is only a hang guard. Returns
# 'ready', 'launcher-exited' or 'cap'; a failure names which, so a slow start never reads as a bug.
function Wait-Ready([scriptblock]$ready, [Diagnostics.Process]$launcher, [int]$capSeconds) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $capSeconds) {
        if (& $ready) { return 'ready' }
        if ($launcher.HasExited) { return $(if (& $ready) { 'ready' } else { 'launcher-exited' }) }
        Start-Sleep -Milliseconds 250
    }
    if (& $ready) { 'ready' } else { 'cap' }
}
# The pid file a payload writes, once it holds BOTH pids: Test-Path alone can see the file the
# moment Set-Content creates it, before the pids are in it.
function Read-Pids([string]$file) {
    if (-not (Test-Path $file)) { return $null }
    $ids = @((Get-Content $file -ErrorAction SilentlyContinue) -split ' ' | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ })
    if ($ids.Count -eq 2) { return $ids }
    $null
}
# The launcher runs with USERPROFILE pointed at the scratch dir, so its records land there.
function Start-Launcher([string]$payload, [string[]]$extra = @(), [string]$run = '') {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $wscript
    $named = @(if ($run) { "/run:$run" })
    $psi.Arguments = (@('//B', '//Nologo', "`"$launcher`"") + $named + @("`"$payload`"") + ($extra | ForEach-Object { "`"$_`"" })) -join ' '
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables['USERPROFILE'] = $scratch
    [System.Diagnostics.Process]::Start($psi)
}
function Watchdogs([string]$payload) {
    @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" | Where-Object { $_.CommandLine -like '*run-hidden-watch.ps1*' -and $_.CommandLine -like "*$payload*" })
}
function RunRecord([string]$payload) {
    $f = Join-Path $runs ([IO.Path]::GetFileNameWithoutExtension($payload) + '.json')
    if (Test-Path $f) { Get-Content -Raw $f | ConvertFrom-Json } else { $null }
}

try {
    # -- 1. a normal exit: the payload's code, a record, no watchdog left behind -----------------
    $p1 = Join-Path $scratch 'exits3.ps1'
    Set-Content $p1 'Start-Sleep -Seconds 4; exit 3'
    $l = Start-Launcher $p1
    # Seen any time while the launcher lives (it outlives the 4 s payload), not within a fixed 3 s.
    $watch1 = Wait-Ready { @(Watchdogs $p1).Count -eq 1 } $l 60
    $l.WaitForExit(30000) | Out-Null
    Check 'a normal exit returns the payload''s code' ($l.HasExited -and $l.ExitCode -eq 3)
    Check "a watchdog ran beside the payload ($watch1)" ($watch1 -eq 'ready')
    $r = RunRecord $p1
    Check 'the run record carries the outcome and the elapsed seconds' ($r -and $r.outcome -eq '3' -and $r.elapsed_s -ge 3 -and $r.watched -eq $true -and $r.ended_at)
    Check 'the watchdog stood down with the launcher' (Wait-Until { @(Watchdogs $p1).Count -eq 0 } 10)
    Check 'the watchdog left no arming file behind' (Wait-Until { @(Get-ChildItem $runs -Filter '*.watch').Count -eq 0 } 10)
    Check 'a normal exit writes no kill row' (-not (Test-Path (Join-Path $runs 'kills.jsonl')))

    # -- 1b. a NAMED run (/run:<name>): a shared payload's runs must not overwrite each other ------
    # The record and arming files take the run's name, not the payload's; the named argument is
    # not handed to the payload; a name outside [A-Za-z0-9._-] is refused (exit 2) before anything runs.
    $p1b = Join-Path $scratch 'shared.ps1'
    Set-Content $p1b 'exit ($args.Count + 4)'
    $l = Start-Launcher $p1b @('one') 'task-a.1'
    $l.WaitForExit(60000) | Out-Null
    Check 'a named run returns the payload''s code, its named argument not handed over' ($l.HasExited -and $l.ExitCode -eq 5)
    $rf = Join-Path $runs 'task-a.1.json'
    $r = if (Test-Path $rf) { Get-Content -Raw $rf | ConvertFrom-Json }
    Check 'a named run records under its NAME, carrying it' ($r -and $r.run -eq 'task-a.1' -and $r.outcome -eq '5' -and $r.payload -eq $p1b)
    Check 'a named run writes no record under the payload''s name' (-not (Test-Path (Join-Path $runs 'shared.json')))
    Check 'a named run''s watchdog left no arming file' (Wait-Until { @(Get-ChildItem $runs -Filter 'task-a.1.*.watch').Count -eq 0 } 10)
    $l = Start-Launcher $p1b @() 'bad*name'
    $l.WaitForExit(30000) | Out-Null
    Check 'a run name outside [A-Za-z0-9._-] is refused with exit 2, nothing recorded' ($l.HasExited -and $l.ExitCode -eq 2 -and -not (Test-Path (Join-Path $runs 'shared.json')))
    $r1 = RunRecord $p1
    Check 'an unnamed run still records under the payload''s name, its run field that name' ($r1 -and $r1.run -eq 'exits3')

    # -- 2. a detached child of a finished payload is left alone ----------------------------------
    $p2 = Join-Path $scratch 'leaves-child.ps1'
    $pidFile2 = Join-Path $scratch 'child2.pid'
    Set-Content $p2 ("`$c = Start-Process powershell -ArgumentList '-NoProfile','-Command','Start-Sleep 60' -WindowStyle Hidden -PassThru; " +
                     "Set-Content '$pidFile2' `$c.Id; exit 0")
    $l = Start-Launcher $p2
    $l.WaitForExit(30000) | Out-Null
    $child2 = [int](Get-Content $pidFile2)
    Start-Sleep -Seconds 5      # longer than one watchdog poll
    Check 'a child left by a payload that FINISHED survives (normal exits are unchanged)' (Alive $child2)
    Stop-Process -Id $child2 -Force -ErrorAction SilentlyContinue

    # -- 3. the launcher killed mid-run: the whole tree goes, and says so ------------------------
    $p3 = Join-Path $scratch 'runs-long.ps1'
    $pidFile3 = Join-Path $scratch 'tree3.pid'
    Set-Content $p3 ("`$c = Start-Process powershell -ArgumentList '-NoProfile','-Command','Start-Sleep 120' -WindowStyle Hidden -PassThru; " +
                     "Set-Content '$pidFile3' (`"`$PID `" + `$c.Id); Start-Sleep -Seconds 120; exit 0")
    $l = Start-Launcher $p3
    # Ready = both pids written AND the watchdog armed (its .watch file: it has found the launcher
    # and started its first snapshot). Killing before it arms tests nothing. The cap stays under the
    # payload's 120 s, so a tree that started is still alive to be killed.
    $start3 = Wait-Ready { (Read-Pids $pidFile3) -and @(Get-ChildItem $runs -Filter 'runs-long.*.watch' -ErrorAction SilentlyContinue).Count -ge 1 } $l 90
    $ready = $start3 -eq 'ready'
    Check "the long payload started and its watchdog armed ($start3)" $ready
    if ($ready) {
        Start-Sleep -Seconds 4      # let the watchdog take at least one snapshot of the tree
        $ids = Read-Pids $pidFile3
        Check 'payload and grandchild are alive before the kill' ((Alive $ids[0]) -and (Alive $ids[1]))
        Stop-Process -Id $l.Id -Force       # what Task Scheduler's limit does: the launcher only
        $gone = Wait-Until { -not (Alive $ids[0]) -and -not (Alive $ids[1]) } 15
        Check 'killing the launcher kills the payload AND its grandchild' $gone
        $r = $null
        $null = Wait-Until { $script:r = RunRecord $p3; $r -and $r.outcome -eq 'killed' } 5
        Check 'the run record reads killed' ($r -and $r.outcome -eq 'killed' -and $null -ne $r.elapsed_s)
        $kf = Join-Path $runs 'kills.jsonl'
        $null = Wait-Until { Test-Path $kf } 10     # the row is written after the record
        $k = @(if (Test-Path $kf) { Get-Content $kf | ConvertFrom-Json })
        Check 'kills.jsonl holds one audit row naming the payload and both pids' (
            $k.Count -eq 1 -and $k[0].payload -eq $p3 -and
            (@($k[0].pids -split ',') -contains "$($ids[0])") -and (@($k[0].pids -split ',') -contains "$($ids[1])"))
        foreach ($i in $ids) { Stop-Process -Id $i -Force -ErrorAction SilentlyContinue }
    }

    # -- 4. what the scheduler ACTUALLY does (opt-in: -Scheduler) ------------------------------
    # Cases 1-3 kill the launcher alone. The scheduler terminates the task's JOB, and a hand-built
    # job does not model it (measured: mine took the Run payload too, the scheduler's does not).
    # The only faithful proof is a real task: a throwaway one with a ONE-minute limit runs a
    # payload that would sleep for minutes; the limit must take the payload and its grandchild,
    # and only a watchdog that outlived the job can write the kill row. Registers and removes a
    # task named zz-run-hidden-selftest, so it is opt-in and takes ~2 minutes.
    if ($Scheduler) {
        $task = 'zz-run-hidden-selftest'
        $p4 = Join-Path $scratch 'runs-past-limit.ps1'
        $pidFile4 = Join-Path $scratch 'tree4.pid'
        Set-Content $p4 ("`$c = Start-Process powershell -ArgumentList '-NoProfile','-Command','Start-Sleep 400' -WindowStyle Hidden -PassThru; " +
                         "Set-Content '$pidFile4' (`"`$PID `" + `$c.Id); Start-Sleep -Seconds 400; exit 0")
        # The task runs with the user's own profile, so its records land in the LIVE task-runs
        # dir; they are removed below by payload name, which is unique to this scratch dir.
        $liveRuns = Join-Path $env:USERPROFILE '.claude\task-runs'
        $a = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument "//B //Nologo `"$launcher`" `"$p4`""
        $pr = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive
        $st = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 1)
        Register-ScheduledTask -TaskName $task -Action $a -Principal $pr -Settings $st -Force | Out-Null
        try {
            Start-ScheduledTask $task
            $ready = Wait-Until { Test-Path $pidFile4 } 30
            Check 'the scheduled payload started' $ready
            if ($ready) {
                $ids = @((Get-Content $pidFile4) -split ' ' | ForEach-Object { [int]$_ })
                $killedByLimit = Wait-Until { (Get-ScheduledTaskInfo $task).LastTaskResult -eq 267014 } 120
                Check 'the task''s one-minute limit fired (267014)' $killedByLimit
                $gone = Wait-Until { -not (Alive $ids[0]) -and -not (Alive $ids[1]) } 60
                Check 'the limit took the payload AND its grandchild' $gone
                $kf = Join-Path $liveRuns 'kills.jsonl'
                $mine = { @(if (Test-Path $kf) { Get-Content $kf | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } | Where-Object { $_.payload -eq $p4 } }) }
                $null = Wait-Until { (& $mine).Count -ge 1 } 30
                $k = @(& $mine)
                $ok4 = ($k.Count -eq 1 -and (@($k[0].pids -split ",") -contains "$($ids[0])"))
                Check "the WATCHDOG outlived the job and wrote the kill row" $ok4
                if (-not $ok4) { Write-Output "     tree $($ids -join ' '); rows: $(@($k) | ConvertTo-Json -Compress)" }
                $rf = Join-Path $liveRuns 'runs-past-limit.json'
                $r = if (Test-Path $rf) { Get-Content -Raw $rf | ConvertFrom-Json }
                Check 'the run record reads killed, timed from the launcher''s start' ($r -and $r.outcome -eq 'killed' -and $r.elapsed_s -ge 55 -and $r.elapsed_s -le 150)
                foreach ($i in $ids) { Stop-Process -Id $i -Force -ErrorAction SilentlyContinue }
            }
        } finally {
            Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $liveRuns 'runs-past-limit.json') -Force -ErrorAction SilentlyContinue
            Remove-Item (Join-Path $liveRuns 'runs-past-limit.*.watch') -Force -ErrorAction SilentlyContinue
            $kf = Join-Path $liveRuns 'kills.jsonl'
            if (Test-Path $kf) {
                $keep = @(Get-Content $kf | Where-Object { $_ -notlike "*$($p4.Replace('\','\\'))*" })
                if ($keep.Count) { Set-Content $kf $keep } else { Remove-Item $kf -Force }
            }
        }
    }
} catch {
    [Console]::Error.WriteLine("run-hidden selftest could not finish: $($_.Exception.Message)")
    exit 2
} finally {
    # A failure names what the launcher actually recorded, or the next reader re-runs to see it.
    if ($fail.Count -and (Test-Path $runs)) {
        Get-ChildItem $runs | ForEach-Object { Write-Output "  -- $($_.Name)"; Get-Content $_.FullName | ForEach-Object { "     $_" } }
    }
    Remove-Item -Recurse -Force $scratch -ErrorAction SilentlyContinue
}

if ($fail.Count) { Write-Output "run-hidden selftest: $($fail.Count) case(s) FAILED"; exit 1 }
Write-Output 'run-hidden selftest: every case held'
exit 0
