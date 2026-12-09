# task-registry-audit.ps1 -- a scheduled task whose definition exists only in the Task Scheduler
# database is a deploy with no source.
#
# THE DEFECT, named by this estate before it had a detector: "fleet-collect-daily was registered
# BY HAND and there is no record of how -- its action, trigger and window style live only in the
# Task Scheduler database on one machine." Rebuild the box and it is gone, with nothing to say it
# ever existed. Audited 2026-08-28: of the non-vendor tasks on this workstation, several were in
# exactly that state, including two whose SCRIPTS were tracked in a repository while their
# REGISTRATION is not.
#
# THE CONVENTION THIS ENFORCES. A checkout's `register-*.ps1` scripts (or a `tasks.json` values file
# for register-tasks.ps1) register a task reproducibly and
# expose `-Check` to report drift. A task covered by one of those is a non-finding. A task
# covered by none is this script's whole subject.
#
# TWO FAILURES, NOT ONE. A task can be untracked, and a task can be tracked and BROKEN -- so this
# also reports a task that is disabled or whose last run genuinely failed. Those are different
# states and collapsing them would hide the second.
#
# AND A THIRD, found 2026-09-20: a task can be tracked and still run code that is not. A registrar
# in the repo whose task's action names a script outside every checkout reproduces the TASK and
# not what it RUNS. See Get-PayloadIssues.
#
# AND A FOURTH, 2026-10-05: a task can be tracked, healthy, pointed at merged code -- and unable
# to fire. `Disabled` is the TASK's switch; a TRIGGER has three more (unticked, EndBoundary,
# Repetition.Duration), each of which leaves the task reading `Ready`. `-Check` reads those
# three on a REPEATING task and two of them (not Duration) on the daily+catch-up path, but
# `-Check` is the manual apply-step check and nothing schedules it, so between installs a
# trigger unticked in the Task Scheduler GUI was watched by nobody. See Get-TriggerIssues, and
# its KNOWN LIMITS for the two knobs it still does not read.
#
# "GENUINELY FAILED" IS NARROWER THAN "NON-ZERO", corrected 2026-09-01. Our detectors follow the
# estate exit convention -- 0 clean, 1 FINDINGS, 2 could not look -- so a tracked task exiting 1
# is a detector that WORKED and found something, which Task Scheduler records as a failure. This
# script read that literally and reported four healthy detectors as broken, itself among them.
# The rule now lives in Get-TaskIssues with a -SelfTest that pins both directions: 1 from a
# tracked detector is silent, 1 from an untracked task is still a finding.
#
# Read-only. It registers, modifies and deletes nothing.
#
# Exit: 0 clean / 1 findings / 2 could not scan.
# THE CONSUMER'S VALUES (-Config <json>, or each as a parameter, which wins):
#   repo_root      the directory whose direct children are the primary checkouts (registrars are
#                  discovered there with git ls-files, never a walk);
#   ours           the regex an action must match to be OURS (see $OURS below) -- inclusion, so a
#                  vendor's task is never judged;
#   desktop_decl   the tracked list of Claude desktop scheduled tasks (_desktop_tasks.ps1); absent =
#                  that scheduler is not judged, and the status file says so (desktop_judged false).
# Relative paths in the config resolve against the config file's directory.
[CmdletBinding()]
param(
    [switch]$Quiet,
    [switch]$SelfTest,
    [string]$Config,
    [string]$StatusFile = "$env:USERPROFILE\.claude\task-registry-status.json",
    [string]$RepoRoot,
    [string]$Ours,
    [string]$DesktopTaskDecl,
    # run-hidden.vbs's per-run records (Get-RunRecordIssues)
    [string]$RunsDir = "$env:USERPROFILE\.claude\task-runs",
    # The Claude desktop app's own scheduler (see _desktop_tasks.ps1), judged against -DesktopTaskDecl.
    [string]$DesktopTaskGlob = "$env:APPDATA\Claude\claude-code-sessions\*\*\scheduled-tasks.json"
)
$ErrorActionPreference = 'Stop'
# Native calls go through Invoke-Native (_native.ps1): under EAP 'Stop' a bare git call
# dies on its first stderr line (a CRLF notice is enough), with exit 1, the FINDINGS code.
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
try { . (Join-Path $PSScriptRoot '_desktop_tasks.ps1'); $null = Get-Command Get-DesktopTaskIssues -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _desktop_tasks.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }

if ($Config) {
    try {
        $_cfgDir = Split-Path -Parent ([IO.Path]::GetFullPath($Config))
        $_cfg = Get-Content -LiteralPath $Config -Raw -ErrorAction Stop | ConvertFrom-Json
    } catch { [Console]::Error.WriteLine("task-registry: cannot read -Config $Config ($($_.Exception.Message)) - nothing was checked"); exit 2 }
    $_abs = { param($p) if (-not $p) { $null } elseif ([IO.Path]::IsPathRooted($p)) { $p } else { [IO.Path]::GetFullPath((Join-Path $_cfgDir $p)) } }
    if (-not $RepoRoot) { $RepoRoot = & $_abs $_cfg.repo_root }
    if (-not $Ours) { $Ours = [string]$_cfg.ours }
    if (-not $DesktopTaskDecl) { $DesktopTaskDecl = & $_abs $_cfg.desktop_decl }
}
if (-not $SelfTest -and (-not $RepoRoot -or -not $Ours)) {
    [Console]::Error.WriteLine('task-registry: needs repo_root and ours (-Config <json>, or -RepoRoot and -Ours) - nothing was checked')
    exit 2
}

# WHICH TASKS ARE OURS: the ones whose ACTION points at project files. The first draft
# excluded vendors by name and path prefix and still reported HP printer monitors, Google
# Play, Xbox DVR and Windows feed sync -- 12 of 18 findings were noise, which is how a
# detector gets muted on its first run.
#
# Inclusion is self-maintaining where exclusion is not: a vendor list rots every time
# something new is installed, while 'the action references our source tree' stays true
# forever and cannot accidentally admit a printer utility.
# The consumer names its own (config `ours`): a regex over the action's executable + arguments.
$OURS = $Ours

# THE JUDGING RULE, pulled out so it can be PROVEN. It decides what counts as a broken task, and
# until 2026-09-01 it was four lines inline with no test -- which is how it spent an unknown
# stretch reporting four healthy detectors as failures.
function Get-TaskIssues {
    # [long], NOT [int]. A task's LastTaskResult is an unsigned HRESULT and Int32 tops out at
    # 2,147,483,647: the live value that broke this on 2026-09-17 was 2147946720, which failed
    # the parameter transformation and aborted the WHOLE scan. The audit then printed
    # `CANNOT SCAN` and exited 2 -- the right exit code, and still blind. Every selftest case
    # used a value that fits (1, 2, 5, 267009, 267011), so nothing here could have caught it.
    param([string]$Owner, [bool]$HasInfo, [long]$LastResult, [string]$State,
          # The RUNNING instance's age and the task's OWN ExecutionTimeLimit, both in
          # minutes, 0 = unknown. Only the refusal rule below reads them.
          [double]$RunningMinutes = 0, [double]$LimitMinutes = 0)

    $issues = @()
    if (-not $Owner) { $issues += 'no tracked script recreates it' }

    # 267011 = "task has not yet run". Reported, not treated as failure: a freshly armed task is
    # expected to look like this, and calling it broken would cry wolf on every new one.
    #
    # EXIT 1 FROM ONE OF OUR OWN DETECTORS IS NOT A BROKEN TASK. Every script a register-*.ps1
    # arms follows this estate's exit convention -- 0 clean, 1 FINDINGS, 2 could not look -- so a
    # detector that found something exits 1 and Task Scheduler dutifully records it as a failure.
    # Measured 2026-09-01: this audit reported 5 findings of which FOUR were exactly that --
    # cloudrun-schedule-daily, stale-proc-hourly, ui-scan-daily, and CIRCULARLY task-registry-daily,
    # which exits 1 because it counted the other three and itself.
    #
    # Four permanent entries meaning "working normally" is the always-present-finding shape: a real
    # failure arrives as a fifth line in a list the reader has learned to skip, and those findings
    # are already surfaced by each detector's own status file. The one genuine finding here -- the
    # Cloudflared service carrying its token on the command line -- was sitting underneath them.
    #
    # NARROW ON PURPOSE. The convention only holds for scripts THIS repo arms, so it applies only
    # when a registrar was found; anything untracked keeps the strict rule, because nothing
    # justifies assuming a stranger's script shares our numbering. And 2 is still reported: "could
    # not look" is a detector that stopped answering, which is the state this plane exists to show.
    # 267009 (0x41301) = "the task is currently running". Not a result at all: it is what the
    # scheduler reports for a task that has not finished, and this audit reads its OWN entry
    # while it runs. Measured 2026-09-06: task-registry-daily reported "last result 267009"
    # against itself on every run, a second circular entry after the exit-1 one above.
    #
    # 267014 (0x41306, SCHED_S_TASK_TERMINATED) IS NOT HEALTHY FOR ONE OF OURS (2026-12-03). It
    # sat in this list from the first commit with no reason given, and it is what a task KILLED
    # AT ITS OWN ExecutionTimeLimit records: doc-rot-daily and worktree-maintain-daily read it
    # every day while their payloads never finished -- and, until run-hidden.vbs grew its
    # watchdog, ran on past the kill. A detector killed before it finished did not finish
    # looking. A stranger's task keeps the allowance: someone ending it by hand is ordinary.
    $ok = if ($Owner) { @(0, 1, 267009, 267011) } else { @(0, 267009, 267011, 267014) }
    # A REFUSED NEW INSTANCE IS JUDGED AGAINST THE TASK'S OWN DECLARED BOUND. 0x800710E0
    # (Win32 4320, 'the operator or administrator has refused the request') is what Task
    # Scheduler returns when a repeat firing is declined because an instance is still alive.
    #
    # TWO WRONG ANSWERS WERE WRITTEN BEFORE THIS ONE, in opposite directions.
    #
    # The first ALLOWED it outright, on the premise that `fleet-refresh-watch` is a long-lived
    # poller whose firings are refused permanently by design. False twice: the script has no
    # loop and no sleep -- its header calls itself cheap, "the common case is one `ssh test -f`
    # that finds nothing and exits" -- and MultipleInstances=IgnoreNew is the
    # New-ScheduledTaskSettingsSet DEFAULT, not a decision anything made. That allowance
    # suppressed the one failure this surface has a documented history of: lines 21-27 of that
    # script record a powershell+ssh pair from one run still alive SEVEN HOURS later, holding a
    # connection to a host that never answered.
    #
    # The second reported EVERY refusal-while-running as an overrun. Also wrong, and the live
    # box said so: the flag this task polls for triggers a REAL collect (winget plus a ~15s
    # Windows Update COM query, ~1 minute), which legitimately outlives a 2-minute cadence. So
    # that rule fires every time the operator presses the FLEET reload button. Measured
    # 2026-09-17: the instance was 5.8 minutes old against a PT15M ExecutionTimeLimit, and the
    # first run of that rule reported it -- a false finding, caught by asking what the number
    # was a property OF rather than by reading the output.
    #
    # THE BOUND COMES FROM THE TASK, so it cannot rot and it is not a threshold anyone picked:
    # a run inside its own ExecutionTimeLimit is slow, not faulty, however far past its cadence.
    # A run PAST that limit is the documented incident -- the limit was supposed to stop it and
    # did not. And a repeating task that declares NO limit has nothing bounding it at all, which
    # is its own finding rather than a silent pass: that is the restrictive default.
    if ($HasInfo -and $LastResult -notin $ok) {
        $refused = ($LastResult -eq 2147946720 -and $State -eq 'Running')
        if (-not $refused) {
            $issues += if ($Owner -and $LastResult -eq 2) { 'last run COULD NOT LOOK (exit 2)' }
                       elseif ($Owner -and $LastResult -eq 267014) {
                           'last run was TERMINATED (267014) - killed at its own ExecutionTimeLimit or ended by hand, so it did not finish looking' }
                       else { "last result $LastResult" }
        } elseif ($LimitMinutes -le 0) {
            $issues += 'a firing was REFUSED while an instance runs, and the task declares NO ExecutionTimeLimit - nothing bounds it'
        } elseif ($RunningMinutes -gt $LimitMinutes) {
            $issues += ('a firing was REFUSED while an instance has run {0:N0}m, past its own {1:N0}m ExecutionTimeLimit - the limit did not stop it' -f $RunningMinutes, $LimitMinutes)
        }
    }
    if ($State -eq 'Disabled') { $issues += 'disabled' }
    return $issues
}

# THE LAUNCHER'S RUN RECORD, judged against the task's OWN limit (2026-12-03). run-hidden.vbs
# writes %USERPROFILE%\.claude\task-runs\<payload>.json on every run: elapsed seconds, the exit
# code or "killed", and whether its watchdog (the thing that makes the limit reach the payload)
# was running. The scheduler's LastTaskResult says a run was killed only AFTER the first kill;
# the record says a run is drifting toward its limit BEFORE it. Pure, so -SelfTest pins it:
# -Record is the parsed json or $null, -LastRunUtc the scheduler's LastRunTime in UTC.
$NEAR_LIMIT = 0.8
function Get-RunRecordIssues {
    param($Record, [double]$LimitMinutes = 0, [datetime]$LastRunUtc = [datetime]::MinValue,
          # the task's State now, and watch-errors.log's lines (run-hidden-watch.ps1's crash log)
          [string]$State = '', [string[]]$WatchErrors = @(),
          # IN FLIGHT, `watched` is not yet known: run-hidden.vbs writes the RUNNING record with
          # watched=False before it launches the watchdog, and only the FINAL record reads the arming
          # file (<payload>.<nonce>.watch). So a running record is judged by that file itself (the
          # same file the launcher reads), after the launcher's own arming grace (2026-12-04: both
          # daily tasks read "NO watchdog" mid-run with live watchdogs and arming files present).
          [bool]$Armed = $false, [datetime]$NowUtc = [datetime]::UtcNow)
    if (-not $Record) { return @() }
    # NO LIMIT, NO LIMIT VERDICTS: killed / near / unwatched are about the task's own limit. The
    # watchdog's own failures (a crash, a stuck RUNNING record, a kill that did not take, a tree it
    # never saw) are reported either way -- a task with no limit can still be ended by hand.
    $limited = $LimitMinutes -gt 0
    # A record from an EARLIER run (the launcher predates the record, or another run of the same
    # payload wrote it) says nothing about this one; two minutes of slack for the start skew.
    # pwsh's ConvertFrom-Json hands back a DateTime, 5.1's a string: a [string] cast of the
    # DateTime drops its Kind and shifts it by the UTC offset, so take a DateTime as it is.
    $_sa = $Record.started_at
    try {
        $started = if ($_sa -is [datetime]) { $_sa.ToUniversalTime() } else { ([datetime]::Parse([string]$_sa)).ToUniversalTime() }
    } catch { return @() }
    if ($LastRunUtc -ne [datetime]::MinValue -and [math]::Abs(($started - $LastRunUtc).TotalMinutes) -gt 2) { return @() }
    $issues = @()
    if ($limited -and $Record.outcome -eq 'running') {
        if (-not $Armed -and ($NowUtc - $started).TotalMinutes -ge 2) {
            $issues += 'running run has NO watchdog (no arming file after 2m) - its ExecutionTimeLimit cannot reach the payload'
        }
    } elseif ($limited -and $Record.watched -ne $true) {
        $issues += 'last run had NO watchdog - its ExecutionTimeLimit could not reach the payload'
    }
    # A WATCHDOG THAT CRASHED leaves its nonce in watch-errors.log -- a log nothing else reads
    if ($Record.nonce) {
        $_we = @($WatchErrors | Where-Object { $_ -like "* nonce=$($Record.nonce) at line *" }) | Select-Object -First 1
        # ...and one that NEVER ARMED (run-hidden-watch.ps1 Exit-NotArmed) leaves `did not arm - <why>`:
        # the run was unguarded, which is a different repair from a watchdog that died mid-run
        if ($_we) {
            $_msg = ($_we -split ': ', 2)[-1]
            if ($_msg -like 'did not arm - *') {
                $issues += ('last run''s watchdog DID NOT ARM, so its limit could not reach the payload (task-runs\watch-errors.log): ' + $_msg.Substring(14))
            } else {
                $issues += ('last run''s watchdog CRASHED (task-runs\watch-errors.log): ' + $_msg)
            }
        }
    }
    if ($Record.outcome -eq 'running' -and $State -and $State -ne 'Running') {
        $issues += 'last run''s record still reads RUNNING but the task is not: the launcher died and no watchdog finished the record - the payload may have run on'
    } elseif ($Record.outcome -eq 'kill-failed') {
        $issues += ('last run was ended and the watchdog could NOT stop pid(s) {0} - still running past the end (task-runs\kills.jsonl)' -f $Record.survivors)
    } elseif ($Record.outcome -eq 'tree-unknown') {
        $issues += 'last run was ended but the watchdog found no live member of the payload tree to kill - NOTHING was stopped, the payload may have run on'
    } elseif ($limited -and $Record.outcome -eq 'killed') {
        $issues += ('last run was KILLED at {0:N0}m by its {1:N0}m limit; the watchdog stopped the payload tree (task-runs\kills.jsonl)' -f ($Record.elapsed_s / 60), $LimitMinutes)
    } elseif ($limited -and $null -ne $Record.elapsed_s -and $Record.elapsed_s -ge $NEAR_LIMIT * $LimitMinutes * 60) {
        $issues += ('last run took {0:N1}m of its {1:N0}m ExecutionTimeLimit - NEAR THE KILL' -f ($Record.elapsed_s / 60), $LimitMinutes)
    }
    return $issues
}

# A TASK-LEVEL `Disabled` IS NOT THE ONLY WAY TO STOP A TASK, and until 2026-10-05 nothing
# scheduled looked at the others. Get-TaskIssues above reads `$t.State`, which is the task's own
# switch; a TRIGGER can be turned off, expired or cut short underneath it while the task keeps
# reading `Ready` and this audit keeps calling it healthy. Three GUI knobs do it:
#
#   Enabled unticked        the trigger never fires. Task: Ready.
#   "Expire" / EndBoundary  it stops firing on a date. A past one is already dark; a future one
#                           is the date it goes dark, which nothing would notice either.
#   Repetition.Duration     "for a duration of" ends the repeating that long after the start
#                           boundary, so a repeating detector stops while its interval, kind and
#                           count all still match.
#
# A registrar change (2026-09-21) taught `-Check` these knobs -- NOT uniformly, and the
# difference decides whether this function is a second reader or the FIRST. `_registrar.ps1`'s
# Assert-TaskRepetition reads all three; Assert-TaskCatchUp, the daily + logon path ELEVEN of the
# thirteen tasks take, reads Enabled and EndBoundary only, and lint_registrars.py R6 requires the
# Duration test `if repeating` alone. So for those eleven, nothing in this estate had read
# Repetition.Duration at all before this function.
#
# And that change closed the APPLY step regardless: `-Check` is run by a human installing a task, never by
# a schedule, so between installs a trigger unticked in Task Scheduler was seen by no watcher at
# all. Same shape as this audit's own subject -- a guard that exists where it cannot fire -- one
# level up: the registrar HAS the rule and nothing invokes it.
#
# KNOWN LIMITS, stated so an absence is a decision and not an oversight. Two further knobs stop a
# trigger while the task reads Ready, and this rule reads NEITHER. lint_registrars.py R6's
# docstring already records both as unread, so they are a standing gap in the estate rather than a
# discovery here:
#   . a FUTURE StartBoundary, the mirror of EndBoundary and strictly worse: an end date in 2040 is
#     the day it goes dark, a start date in 2040 is dark NOW. Telling future from past needs a
#     trusted clock, and on the day this was written the clock this workstation handed its OWN market-hours
#     fence was 8h35m behind the box, the host and GitHub -- a rule designed against that reading
#     could not be trusted in either direction. Deferred for that reason, not forgotten.
#   . a logon trigger bound to another UserId, which never fires for this operator.
# Measured 2026-10-05: no live StartBoundary is in the future and all 11 catch-ups are bound to
# this operator, so neither is biting -- which is the only reason this ships without them.
#
# SCOPED TO THE TASKS THIS AUDIT ALREADY CLAIMS, which is the $OURS set, and that is a decision
# measured rather than assumed. On 2026-10-05, over this workstation's 224 tasks: 13 TRIGGERS are
# disabled, 8 carry an EndBoundary (HP's Printer Health Monitor ends 2040, Windows feed sync 2036),
# 5 carry a Repetition.Duration (two Zoom tasks, Comet, Workplace Join, CertificateServicesClient),
# and 62 TASKS declare NO trigger at all. Every one of those is vendor, outside $OURS, and none is
# a defect -- an installer is entitled to a sunset date, and a task Windows runs only on demand is
# entitled to no trigger.
#
# COUNTED IN BOTH UNITS, because mixing them is how a measurement stops being checkable: run
# unscoped over all 224 this rule returns 88 FINDINGS across 80 TASKS (62 + 18; the 13/8/5 above
# are triggers and several share a task). Either number is the always-present-finding shape the
# exit-code rule above already had to be rescued from. The 13 tasks the audit does claim held 23
# triggers that day, every one Enabled, with no EndBoundary and no Duration, and the rule returns
# nothing for all 13 -- so it starts silent and any finding is a change.
function Get-TriggerIssues {
    # Reads the LIVE trigger objects by their own property paths -- $_.Enabled, $_.EndBoundary,
    # $_.Repetition.Duration, $_.CimClass.CimClassName -- and the selftest's fakes mirror that
    # shape. Projecting them into flat fields first would put the property names in live-only
    # code that no case here could prove, and a typo there (Interval for Duration) reads as a
    # clean run forever.
    param([object[]]$Triggers)

    # NO TRIGGER IS A STATE, not a disabled trigger. A task with no triggers returns $null from
    # $t.Triggers -- 62 of this workstation's 224 tasks -- and it must not be reported as "a trigger
    # is disabled": that finding would be true-sounding for the wrong reason, which is worse than a
    # miss because the message misdirects the repair.
    #
    # WHICH LINE ACTUALLY CLOSES THAT, measured rather than assumed -- the first draft of this
    # comment credited the wrong one. The `[object[]]` PARAMETER TYPE does it: bound to that type,
    # $null yields `@($Triggers).Count` of 0, where an untyped parameter would give 1 (a one-element
    # array holding $null, whose .Enabled is $null and so fails `-ne $true`). Loosening the type
    # alone does NOT reopen the trap, and an earlier draft of this comment said it did: the
    # Where-Object below strips that lone $null by itself, leaving Count 0 and the same no-trigger
    # finding. Either guard closes the trap here; both have to go for it to reopen. The
    # Where-Object additionally covers a null ELEMENT beside a real trigger, which the parameter
    # type does not -- not a live shape (zero across all 247 live triggers) and the one the
    # `trigger+null-beside-healthy` case pins.
    $real = @(@($Triggers) | Where-Object { $null -ne $_ })
    if ($real.Count -eq 0) {
        return @('declares NO trigger at all - nothing on a clock fires it, only a hand run')
    }

    $issues = @()
    # The index is over the SURVIVING triggers, so a dropped null ahead of a real one would shift
    # it (live trigger 2 reported as trigger 1). Unreachable today -- no live trigger collection
    # holds a null element -- and the kind name beside it disambiguates the daily+logon pair either
    # way. Named so it is not re-found as a discovery.
    $n = 0
    foreach ($tr in $real) {
        $n++
        $what = "trigger $n ($($tr.CimClass.CimClassName))"
        # -ne $true, NOT -eq $false: an Enabled that does not read back is not evidence the
        # trigger is on. Same direction as the registrars'.
        if ($tr.Enabled -ne $true) {
            $issues += "$what is DISABLED - it cannot fire, and the task still reads Ready"
        }
        # [string] IS LOAD-BEARING. An unset EndBoundary or Duration reads back $null, not '',
        # and `$null -ne ''` is TRUE in PowerShell -- uncast, both rules below fire on every
        # healthy trigger, which is measured and not theoretical (lint_registrars.py R6 exists
        # for the same cast in _registrar.ps1).
        if ([string]$tr.EndBoundary -ne '') {
            $issues += "$what EXPIRES $([string]$tr.EndBoundary) - after that it never fires again, and the task still reads Ready"
        }
        # The DURATION, not the Interval. The interval is the schedule and every repeating task
        # here has one; the duration is how long the repeating lasts, and no registrar sets it.
        #
        # WORDED TO WHAT IT ACTUALLY PROVES, which is narrower than "dark". On the one-shot
        # MSFT_TaskTimeTrigger all three of our repeating detectors use, a Duration ends the
        # repeating for good and the detector IS dark. On a Daily or Weekly trigger it bounds the
        # repeat window WITHIN each occurrence -- the trigger still fires every day, it just stops
        # repeating partway through. Claiming "never fires again" there would send the operator
        # hunting a dark detector that is running, so the message says what stopped and leaves the
        # consequence to the kind it names.
        if ([string]$tr.Repetition.Duration -ne '') {
            $issues += "$what STOPS REPEATING $([string]$tr.Repetition.Duration) after its start boundary - no registrar sets a duration, and on a one-shot time trigger that ends the repeating for good"
        }
        # A DAILY OR WEEKLY SLOT PINNED TO A UTC INSTANT (2026-12-06). PS 5.1's
        # New-ScheduledTaskTrigger writes StartBoundary with a 'Z'; the scheduler then fires at that
        # fixed UTC time, so the LOCAL slot moves an hour at every DST change and the order the
        # registrars stagger work in (worktree reap 08:00 BEFORE the doc-rot census 08:30) inverts
        # each winter. _registrar.ps1 now writes local time and -Check compares the slot; this is
        # the watcher between installs, because nothing schedules -Check. Daily/weekly only: a
        # repeating trigger's start is an anchor for its interval, not a slot.
        if ($tr.CimClass.CimClassName -in 'MSFT_TaskDailyTrigger', 'MSFT_TaskWeeklyTrigger' -and
            [string]$tr.StartBoundary -match '(Z|[+-]\d\d:\d\d)$') {
            $issues += "$what starts at $([string]$tr.StartBoundary), a UTC instant - its local slot moves an hour at every DST change; re-run its registrar, which writes local time"
        }
    }
    return $issues
}

# A TRACKED REGISTRAR DOES NOT MAKE A TRACKED PAYLOAD. Ownership above asks "does some
# register-*.ps1 name this task", and for `Docker Disk Compaction` the answer was yes from
# 2026-08-28 -- scripts/docker-maint/register-task.ps1 -- while the task's action ran
# a launcher under the user's tools folder, in no repository. This audit called it
# reproducible and was wrong in the way that matters: nothing merged could reach it, and the
# registrar's own header said so in prose that no check read. Measured 2026-09-20 over the 12
# tasks this audit calls ours: that one task was the only action naming a script outside
# $RepoRoot, so this rule is exactly as wide as the defect.
#
# It also watches the regression: the stale registrar is still on disk in tools/docker-maint,
# and running it would point the task back there with nothing else to notice.
#
# A PAYLOAD THAT DOES NOT EXIST IS THE OTHER HALF, and for a tracked task it is SILENT without
# this: a missing launcher makes wscript exit 1, and Get-TaskIssues reads 1 from a tracked task
# as a detector reporting findings. That covers a checkout moved or re-cloned, run-hidden.vbs
# renamed, and a 2026-09-20 incident -- a task registered from a session
# worktree, whose paths start with $RepoRoot and so pass the location test, and vanish when the
# worktree is removed. Review found all three invisible (2026-09-21).
#
# Only paths it can READ are judged -- a drive-rooted script path in the action. An env-var or
# relative path is not claimed to be anywhere, nor claimed missing.
#
# TOKENS, NOT A REGEX OVER THE LINE. The first version matched lazily across spaces from the first
# drive letter to the first script extension, so `C:\Python312\python.exe C:\...\repos\x.py` was
# ONE "path" and read as outside, while `<repo>\.venv\Scripts\python.exe C:\tools\outside.py`
# started inside and read as fine -- wrong in both directions, on shapes no live task had yet.
# Execute is one path even with spaces in it; Arguments is split on quotes and whitespace.
function Get-PayloadPaths([string]$Execute, [string]$Arguments) {
    $tokens = @(([string]$Execute).Trim().Trim('"'))
    foreach ($m in [regex]::Matches([string]$Arguments, '"([^"]*)"|(\S+)')) {
        $tokens += $(if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value })
    }
    @($tokens | Where-Object { $_ -match '(?i)^[a-z]:\\.*\.(?:ps1|psm1|vbs|py|cmd|bat|js|mjs)$' })
}
# The name run-hidden.vbs files this task's run record under: the action's `/run:<name>` (same
# charset the launcher accepts), else the payload's base name -- the launcher's own RunKey rule.
function Get-RunKey([string]$Arguments, [string]$Payload) {
    $m = [regex]::Match([string]$Arguments, '(?:^|\s)/run:([A-Za-z0-9._-]+)(?=\s|$)')
    if ($m.Success) { return $m.Groups[1].Value }
    [IO.Path]::GetFileNameWithoutExtension($Payload)
}
function Get-PayloadIssues {
    # -Exists is a parameter so the selftest can judge a path without the filesystem.
    param([string[]]$Paths, [string]$Root,
          [scriptblock]$Exists = { param($p) Test-Path -LiteralPath $p -PathType Leaf })
    # The separator is part of the prefix: `...\source\repos-old\x.ps1` is NOT under `...\source\repos`.
    $under = $Root.TrimEnd('\') + '\'
    $issues = @()
    foreach ($p in @($Paths)) {
        if (-not $p) { continue }
        if (-not $p.StartsWith($under, [System.StringComparison]::OrdinalIgnoreCase)) {
            $issues += "runs $p, which is in no checkout - nothing merged reaches it"
        }
        if (-not (& $Exists $p)) {
            $issues += "runs $p, which does NOT EXIST - it fails at its next firing, and a missing launcher exits 1, which reads as healthy for a tracked task"
        }
    }
    return $issues
}

# THE ELEVATED SET IS THE ALLOWLIST, and everything else is exposure. THIS IS THE INVERSION OF
# WHAT THIS FUNCTION DID FIRST, and the difference is which branch is the reassuring one.
#
# It began as a list of five BAD patterns (\Users$, Everyone, INTERACTIVE, Authenticated Users,
# ALL APPLICATION PACKAGES) with 'no non-admin read' as the default -- so every principal it did
# not recognise read as hardened: a named standard user, LOCAL SERVICE, NETWORK SERVICE, Power
# Users, Remote Desktop Users, a domain group, an unresolved SID, a localised group name, and an
# EMPTY LIST. A safety classifier's default branch must be the restrictive one; that one was not.
#
# NOT HYPOTHETICAL ON THE ONE LIVE HIT. Measured 2026-09-17 against the Cloudflared service key:
# SIX ACEs grant read, and the sixth is `S-1-15-3-1024-1065365936-...`, an unresolved AppContainer
# capability SID holding ReadKey. The old regex matched neither its name nor its shape, so the
# detector's own headline instance was already being classified wrong in one of its six rows.
#
# Localisation now fails in the SAFE direction: a German `BUILTIN\Administratoren` misses the
# allowlist and is over-reported, where the old shape would have silently called
# `BUILTIN\Benutzer` elevated. Over-reporting an admin group is an argument; hiding a standard
# user is a missed credential. Well-known SIDs are listed beside the names so an ACE whose
# principal does not resolve is still judged correctly.
$ELEVATED = '(?i)^(BUILTIN\\Administrators|NT AUTHORITY\\SYSTEM|NT SERVICE\\TrustedInstaller|CREATOR OWNER|S-1-5-32-544|S-1-5-18|S-1-3-0|S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464)$'

function Get-CredExposure {
    param([string[]]$ReadPrincipals, [bool]$AclReadable)
    if (-not $AclReadable) {
        return 'credential on the command line; COULD NOT READ the service key ACL, so who can see it is UNKNOWN'
    }
    # A LIVE SERVICE KEY ALWAYS GRANTS READ TO SYSTEM AND Administrators, so an empty list here
    # cannot mean 'nobody can read it' -- it means the rights filter matched nothing and this
    # function is BLIND. Reading that as the hardened answer is the same defect one level down.
    if (@($ReadPrincipals).Count -eq 0) {
        return 'credential on the command line; the ACL read granted read to NOBODY, which cannot be true of a live service key - the rights filter is blind, so who can see it is UNKNOWN'
    }
    $nonAdmin = @($ReadPrincipals | Where-Object { $_ -and $_ -notmatch $ELEVATED })
    if ($nonAdmin.Count -eq 0) {
        return 'credential on the command line; every principal granted read is elevated, so exposure is limited to elevated contexts'
    }
    return "credential on the command line - readable without elevation by: $($nonAdmin -join ', ')"
}

# THE REGISTRARS, from `git ls-files` in each PRIMARY checkout under $Root -- never a filesystem
# walk. Until 2026-11-04 this was `Get-ChildItem $RepoRoot -Recurse -Include register-*.ps1`,
# filtered AFTER the walk: it descended every worktree (578 of them that morning), node_modules
# and .venv, and measured past 280s on its own. The daily task died at its ExecutionTimeLimit
# (0x41306) and a hand run hung with no output, so the auditor of scheduled tasks was itself the
# unhealthy task nobody saw. The estate rule is older than the bug: index from git ls-files (a
# walk also counts untracked files, which cannot recreate a task after a rebuild).
# A primary checkout is a direct child of $Root whose .git is a DIRECTORY; a worktree's .git is a
# file, and its registrars are its repo's anyway. A repo git cannot list is RETURNED in .Failed,
# never dropped: its tasks would read as "no registrar", so the caller must say why.
# WHO OWNS A TASK: a registrar that assigns it to $taskName or hands it to Register/Set-ScheduledTask,
# or a VALUES FILE (tasks.json, register-tasks.ps1) whose row names it as "task_name". A mention
# anywhere else -- a comment, a description, another key -- owns nothing (see the loop's note).
function Get-TaskOwner {
    param([Parameter(Mandatory = $true)][string]$Name, [Parameter(Mandatory = $true)][hashtable]$Registrars)
    $esc = [regex]::Escape($Name)
    ($Registrars.GetEnumerator() | Sort-Object Key | Where-Object {
        if ($_.Key -like '*tasks.json') { $_.Value -match ('"task_name"\s*:\s*"' + $esc + '"') }
        else {
            $_.Value -match "\`$taskName\s*=\s*['`"]$esc['`"]" -or
            $_.Value -match "(Register|Set)-ScheduledTask[^`n]*$esc"
        }
    } | Select-Object -First 1).Key
}

function Get-RegistrarFiles {
    param([Parameter(Mandatory = $true)][string]$Root)
    $files = @(); $failed = @()
    foreach ($d in @(Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue)) {
        if (-not (Test-Path -LiteralPath (Join-Path $d.FullName '.git') -PathType Container)) { continue }
        $dir = $d.FullName
        # core.quotepath=off: a non-ASCII path comes back as itself, not C-quoted and unreadable.
        $ls = Invoke-Native { git -C $dir -c core.quotepath=off ls-files -- ':(glob)**/register-*.ps1' ':(glob)**/*install*.ps1' ':(glob)**/tasks.json' }
        if ($ls.Rc -ne 0) { $failed += $d.Name; continue }
        foreach ($rel in @($ls.Out)) { if ($rel) { $files += (Join-Path $dir ($rel -replace '/', '\')) } }
    }
    [pscustomobject]@{ Files = [string[]]$files; Failed = [string[]]$failed }
}

# A BLIND LOOKUP MUST NOT JUDGE. Review of the git-ls-files change (2026-11-04) ran it with git off
# PATH: every checkout landed in .Failed, a Write-Warning went nowhere under -Quiet, and the status
# file said `state: ok` with all 25 tasks "unreproducible", exit 1. A checker that cannot reach a
# file must not claim it is missing -- so a failed repo, an empty result (wrong $RepoRoot) or an
# unreadable registrar THROWS, and the caller's catch records cannot_scan and exits 2.
function Assert-RegistrarScan {
    param([Parameter(Mandatory = $true)]$Found, [string[]]$Unreadable = @())
    if (@($Found.Failed).Count) { throw ("registrar discovery: git could not list " + ($Found.Failed -join ', ')) }
    if (-not @($Found.Files).Count) { throw "registrar discovery: no registrar found under $RepoRoot - wrong root, or git saw nothing" }
    if (@($Unreadable).Count) { throw ("registrar discovery: could not read " + ($Unreadable -join ', ')) }
}

if ($SelfTest) {
    $fails = @()
    # THE COUNT IS THE RUN'S, not a number in prose. The success line said 'seven cases' when
    # there were nine and then 'seventeen' when there were nineteen -- a hardcoded tally that
    # nothing updates is the same defect this estate fixed in a CI comment and a sweep summary.
    $script:checks = 0
    function Check($label, $got, $expect) {
        $script:checks++
        $g = @($got) -join '; '
        if ($g -ne $expect) { $script:fails += "$label -> '$g' (expected '$expect')" }
    }
    # REGISTRAR -Check's SETTINGS RULE (_registrar.ps1 Get-TaskSettingsDrift), both directions:
    # a matching task is current, a drifted limit or priority is not, PT1H is 60 minutes, and an
    # unreadable limit is drift rather than a pass.
    . (Join-Path $PSScriptRoot '_registrar.ps1')
    $S = { param($l, $p) [pscustomobject]@{ ExecutionTimeLimit = $l; Priority = $p } }
    Check 'settings: match' ($null -eq (Get-TaskSettingsDrift (& $S 'PT15M' 5) 15 5)) 'True'
    Check 'settings: priority drift' ($null -ne (Get-TaskSettingsDrift (& $S 'PT15M' 7) 15 5)) 'True'
    Check 'settings: limit drift' ($null -ne (Get-TaskSettingsDrift (& $S 'PT15M' 5) 16 5)) 'True'
    Check 'settings: PT1H is 60 minutes' ($null -eq (Get-TaskSettingsDrift (& $S 'PT1H' 7) 60 7)) 'True'
    Check 'settings: an empty limit is drift' ($null -ne (Get-TaskSettingsDrift (& $S '' 7) 15 7)) 'True'
    Check 'settings: an unparseable limit is drift' ($null -ne (Get-TaskSettingsDrift (& $S 'fifteen' 7) 15 7)) 'True'
    # the regression this rule was changed for: our own detector, findings, healthy
    Check 'tracked+1' (Get-TaskIssues -Owner 'register-ui-scan-task.ps1' -HasInfo $true -LastResult 1 -State 'Ready') ''
    # ...but a STRANGER's task exiting 1 is still a finding: we cannot assume its numbering
    Check 'untracked+1' (Get-TaskIssues -Owner '' -HasInfo $true -LastResult 1 -State 'Ready') `
          'no tracked script recreates it; last result 1'
    # "could not look" must stay visible, and must not read as an ordinary failure
    Check 'tracked+2' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 2 -State 'Ready') `
          'last run COULD NOT LOOK (exit 2)'
    # a real crash is still a finding
    Check 'tracked+5' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 5 -State 'Ready') 'last result 5'
    # a task that is RUNNING (this audit reading itself) is not a failed one, tracked or not
    Check 'tracked+running' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 267009 -State 'Running') ''
    Check 'untracked+running' (Get-TaskIssues -Owner '' -HasInfo $true -LastResult 267009 -State 'Running') 'no tracked script recreates it'
    # a freshly armed task is not broken
    Check 'tracked+notrun' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 267011 -State 'Ready') ''
    # disabled is orthogonal to the exit code and must survive the exit-code allowance
    Check 'tracked+1+disabled' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 1 -State 'Disabled') 'disabled'
    # -- WHO CAN READ A SERVICE'S COMMAND LINE (three states, none assumed) --
    Check 'cred+users' (Get-CredExposure -ReadPrincipals @('BUILTIN\Administrators','BUILTIN\Users') -AclReadable $true) `
          'credential on the command line - readable without elevation by: BUILTIN\Users'
    # an AppContainer package is a LOWER bar than a local user and must not be filtered out
    Check 'cred+appcontainer' (Get-CredExposure -ReadPrincipals @('APPLICATION PACKAGE AUTHORITY\ALL APPLICATION PACKAGES') -AclReadable $true) `
          'credential on the command line - readable without elevation by: APPLICATION PACKAGE AUTHORITY\ALL APPLICATION PACKAGES'
    # hardened: still a finding, but it must NOT claim non-admin exposure
    Check 'cred+adminonly' (Get-CredExposure -ReadPrincipals @('BUILTIN\Administrators','NT AUTHORITY\SYSTEM','CREATOR OWNER') -AclReadable $true) `
          'credential on the command line; every principal granted read is elevated, so exposure is limited to elevated contexts'
    # an unreadable ACL says UNKNOWN rather than picking the reassuring or the alarming answer
    Check 'cred+noacl' (Get-CredExposure -ReadPrincipals @() -AclReadable $false) `
          'credential on the command line; COULD NOT READ the service key ACL, so who can see it is UNKNOWN'
    # AN UNSIGNED HRESULT, which is what a real failure looks like and what no case used until
    # it took the scan down. 2147946720 > Int32.MaxValue.
    Check 'tracked+hresult' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 2147946720 -State 'Ready') `
          'last result 2147946720'
    Check 'untracked+hresult' (Get-TaskIssues -Owner '' -HasInfo $true -LastResult 2147946720 -State 'Ready') `
          'no tracked script recreates it; last result 2147946720'
    # REFUSED + RUNNING, INSIDE ITS OWN LIMIT: slow, not faulty. This is the live steady state
    # when the FLEET reload button has been pressed and the real collect is running -- 5.8
    # minutes against a 15-minute limit, measured 2026-09-17. Two earlier versions of this rule
    # got this case wrong in opposite directions, so it is pinned from both sides.
    Check 'refused+running+inside-limit' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 2147946720 -State 'Running' -RunningMinutes 5.8 -LimitMinutes 15) ''
    # ...and PAST the limit is the documented incident: the limit was meant to stop it.
    Check 'refused+running+past-limit' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 2147946720 -State 'Running' -RunningMinutes 420 -LimitMinutes 15) `
          'a firing was REFUSED while an instance has run 420m, past its own 15m ExecutionTimeLimit - the limit did not stop it'
    # exactly AT the limit is inside it -- the scheduler has not given up yet either
    Check 'refused+running+at-limit' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 2147946720 -State 'Running' -RunningMinutes 15 -LimitMinutes 15) ''
    # NO LIMIT DECLARED is not a pass. A repeating task with nothing bounding it is the shape
    # that produced a seven-hour ssh, and the absence of a bound cannot be judged against one.
    Check 'refused+running+no-limit' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 2147946720 -State 'Running') `
          'a firing was REFUSED while an instance runs, and the task declares NO ExecutionTimeLimit - nothing bounds it'
    Check 'refused+running+no-limit+untracked' (Get-TaskIssues -Owner '' -HasInfo $true -LastResult 2147946720 -State 'Running') `
          'no tracked script recreates it; a firing was REFUSED while an instance runs, and the task declares NO ExecutionTimeLimit - nothing bounds it'
    # refused while NOTHING is running reads as the plain result code: there was no instance to
    # refuse for, so the refusal story does not apply and the number is all we know
    Check 'refused+notrunning' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 2147946720 -State 'Ready') `
          'last result 2147946720'
    # A task currently Running whose LAST completed run genuinely failed is still a plain
    # failure -- Running does not reclassify it, and the refusal wording must not leak onto it.
    Check 'realfail+running' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 5 -State 'Running') `
          'last result 5'
    # -- THE PRINCIPALS THE OLD CLASSIFIER CALLED HARDENED. Every one of these returned
    # 'no non-admin read' when the rule was a list of bad names with a reassuring default.
    # The live one first: an AppContainer capability SID that does not resolve, taken from the
    # real Cloudflared key, where it is one of six ACEs granting ReadKey.
    Check 'cred+unresolved-capability-sid' (Get-CredExposure -AclReadable $true -ReadPrincipals @(
          'BUILTIN\Administrators','S-1-15-3-1024-1065365936-1281604716-3511738428-1654721687')) `
          'credential on the command line - readable without elevation by: S-1-15-3-1024-1065365936-1281604716-3511738428-1654721687'
    # a named local standard user -- the plainest form of the thing this detector is for
    Check 'cred+named-user' (Get-CredExposure -AclReadable $true -ReadPrincipals @('HOST\standarduser')) `
          'credential on the command line - readable without elevation by: HOST\standarduser'
    # service accounts are NOT elevated, and a compromised service running as one reads the key
    Check 'cred+service-accounts' (Get-CredExposure -AclReadable $true -ReadPrincipals @(
          'NT AUTHORITY\LOCAL SERVICE','NT AUTHORITY\NETWORK SERVICE')) `
          'credential on the command line - readable without elevation by: NT AUTHORITY\LOCAL SERVICE, NT AUTHORITY\NETWORK SERVICE'
    # two BUILTIN groups that are not Administrators. 'BUILTIN\' is not an elevation.
    Check 'cred+builtin-nonadmin' (Get-CredExposure -AclReadable $true -ReadPrincipals @(
          'BUILTIN\Power Users','BUILTIN\Remote Desktop Users')) `
          'credential on the command line - readable without elevation by: BUILTIN\Power Users, BUILTIN\Remote Desktop Users'
    # a localised Administrators group misses the allowlist and is OVER-reported. Asserted on
    # purpose: the failure direction is the argument for the inversion, not a bug to fix later.
    Check 'cred+localised-admins-overreports' (Get-CredExposure -AclReadable $true -ReadPrincipals @('BUILTIN\Administratoren')) `
          'credential on the command line - readable without elevation by: BUILTIN\Administratoren'
    # ...while its well-known SID is judged correctly however the name renders
    Check 'cred+admins-by-sid' (Get-CredExposure -AclReadable $true -ReadPrincipals @('S-1-5-32-544','S-1-5-18')) `
          'credential on the command line; every principal granted read is elevated, so exposure is limited to elevated contexts'
    # AN EMPTY LIST WITH A READABLE ACL IS BLIND, NOT HARDENED. Every live service key grants
    # read to SYSTEM, so this state means the rights filter matched nothing.
    Check 'cred+readable-but-empty' (Get-CredExposure -AclReadable $true -ReadPrincipals @()) `
          'credential on the command line; the ACL read granted read to NOBODY, which cannot be true of a live service key - the rights filter is blind, so who can see it is UNKNOWN'
    # a clean tracked task is silent
    Check 'tracked+0' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 0 -State 'Ready') ''
    # 267014: KILLED at its limit is a finding for ours (doc-rot-daily read it daily), not for a stranger's
    Check 'tracked+terminated' (Get-TaskIssues -Owner 'x.ps1' -HasInfo $true -LastResult 267014 -State 'Ready') `
          'last run was TERMINATED (267014) - killed at its own ExecutionTimeLimit or ended by hand, so it did not finish looking'
    Check 'untracked+terminated' (Get-TaskIssues -Owner '' -HasInfo $true -LastResult 267014 -State 'Ready') 'no tracked script recreates it'
    # -- THE LAUNCHER'S RUN RECORD, both directions --
    $_t = [datetime]::Parse('2026-12-02T13:30:01Z').ToUniversalTime()
    $_r = { param($e, $o, $w = $true) [pscustomobject]@{ started_at = '2026-12-02T13:30:02Z'; elapsed_s = $e; outcome = $o; watched = $w } }
    Check 'record+healthy' (Get-RunRecordIssues -Record (& $_r 300 '0') -LimitMinutes 15 -LastRunUtc $_t) ''
    Check 'record+findings-exit-is-not-a-kill' (Get-RunRecordIssues -Record (& $_r 300 '1') -LimitMinutes 15 -LastRunUtc $_t) ''
    Check 'record+near-limit' (Get-RunRecordIssues -Record (& $_r 760 '0') -LimitMinutes 15 -LastRunUtc $_t) `
          'last run took 12.7m of its 15m ExecutionTimeLimit - NEAR THE KILL'
    Check 'record+killed' (Get-RunRecordIssues -Record (& $_r 900 'killed') -LimitMinutes 15 -LastRunUtc $_t) `
          'last run was KILLED at 15m by its 15m limit; the watchdog stopped the payload tree (task-runs\kills.jsonl)'
    Check 'record+unwatched' (Get-RunRecordIssues -Record (& $_r 10 '0' $false) -LimitMinutes 15 -LastRunUtc $_t) `
          'last run had NO watchdog - its ExecutionTimeLimit could not reach the payload'
    # a record from ANOTHER run says nothing about this one; no record or no limit is no verdict
    Check 'record+stale' (Get-RunRecordIssues -Record (& $_r 900 'killed') -LimitMinutes 15 -LastRunUtc $_t.AddDays(1)) ''
    Check 'record+none' (Get-RunRecordIssues -Record $null -LimitMinutes 15 -LastRunUtc $_t) ''
    Check 'record+nolimit' (Get-RunRecordIssues -Record (& $_r 900 'killed') -LimitMinutes 0 -LastRunUtc $_t) ''
    # -- the watchdog's own failures: a stuck RUNNING record, a kill that did not take, a crash --
    # the launcher writes the RUNNING record with watched=False, always (run-hidden.vbs WriteRun ... "running", False)
    $_rr = & $_r $null 'running' $false
    Check 'record+running-not-running' (Get-RunRecordIssues -Record $_rr -LimitMinutes 15 -LastRunUtc $_t -State 'Ready' -Armed $true) `
          'last run''s record still reads RUNNING but the task is not: the launcher died and no watchdog finished the record - the payload may have run on'
    Check 'record+running-is-running' (Get-RunRecordIssues -Record $_rr -LimitMinutes 15 -LastRunUtc $_t -State 'Running' -Armed $true) ''
    # in flight, the arming file decides -- never the placeholder watched=False (2026-12-04 false finding)
    Check 'record+running-armed' (Get-RunRecordIssues -Record $_rr -LimitMinutes 15 -LastRunUtc $_t -State 'Running' -Armed $true -NowUtc $_t.AddMinutes(9)) ''
    Check 'record+running-unarmed-grace' (Get-RunRecordIssues -Record $_rr -LimitMinutes 15 -LastRunUtc $_t -State 'Running' -NowUtc $_t.AddSeconds(30)) ''
    Check 'record+running-unarmed' (Get-RunRecordIssues -Record $_rr -LimitMinutes 15 -LastRunUtc $_t -State 'Running' -NowUtc $_t.AddMinutes(5)) `
          'running run has NO watchdog (no arming file after 2m) - its ExecutionTimeLimit cannot reach the payload'
    Check 'record+running-unarmed-nolimit' (Get-RunRecordIssues -Record $_rr -LimitMinutes 0 -LastRunUtc $_t -State 'Running' -NowUtc $_t.AddMinutes(5)) ''
    $_kf = & $_r 900 'kill-failed'; $_kf | Add-Member -NotePropertyName survivors -NotePropertyValue '4242'
    Check 'record+kill-failed' (Get-RunRecordIssues -Record $_kf -LimitMinutes 15 -LastRunUtc $_t) `
          'last run was ended and the watchdog could NOT stop pid(s) 4242 - still running past the end (task-runs\kills.jsonl)'
    # an EMPTY tree is never a kill (review 2026-12-03: WMI hung for the whole run read "killed")
    Check 'record+tree-unknown' (Get-RunRecordIssues -Record (& $_r 900 'tree-unknown') -LimitMinutes 15 -LastRunUtc $_t) `
          'last run was ended but the watchdog found no live member of the payload tree to kill - NOTHING was stopped, the payload may have run on'
    # with NO limit the watchdog's own failures still report; the limit verdicts do not
    Check 'record+nolimit-tree-unknown' (Get-RunRecordIssues -Record (& $_r 900 'tree-unknown') -LimitMinutes 0 -LastRunUtc $_t) `
          'last run was ended but the watchdog found no live member of the payload tree to kill - NOTHING was stopped, the payload may have run on'
    Check 'record+nolimit-unwatched' (Get-RunRecordIssues -Record (& $_r 10 '0' $false) -LimitMinutes 0 -LastRunUtc $_t) ''
    $_cr = & $_r 300 '0'; $_cr | Add-Member -NotePropertyName nonce -NotePropertyValue 'N1'
    $_wl = @('2026-12-02T13:31:00Z C:\x\p.ps1 nonce=N0 at line 9: other run', '2026-12-02T13:31:00Z C:\x\p.ps1 nonce=N1 at line 70: Access is denied')
    Check 'record+watch-crash' (Get-RunRecordIssues -Record $_cr -LimitMinutes 15 -LastRunUtc $_t -WatchErrors $_wl) `
          'last run''s watchdog CRASHED (task-runs\watch-errors.log): Access is denied'
    $_na = & $_r 300 '0' $false; $_na | Add-Member -NotePropertyName nonce -NotePropertyValue 'N2'
    $_wl2 = @('2026-12-05T21:17:00Z C:\x\p.ps1 nonce=N2 at line 120: did not arm - launcher pid 42 is gone or cannot be opened')
    Check 'record+watch-not-armed' (Get-RunRecordIssues -Record $_na -LimitMinutes 10 -LastRunUtc $_t -WatchErrors $_wl2) `
          ('last run had NO watchdog - its ExecutionTimeLimit could not reach the payload; ' +
           'last run''s watchdog DID NOT ARM, so its limit could not reach the payload (task-runs\watch-errors.log): launcher pid 42 is gone or cannot be opened')
    $_cr2 = & $_r 300 '0'; $_cr2 | Add-Member -NotePropertyName nonce -NotePropertyValue 'N2'
    Check 'record+watch-crash-other-run' (Get-RunRecordIssues -Record $_cr2 -LimitMinutes 15 -LastRunUtc $_t -WatchErrors $_wl) ''
    # pwsh hands started_at back as a DateTime: it must still match its run
    $_dt = [pscustomobject]@{ started_at = [datetime]::Parse('2026-12-02T13:30:02Z').ToUniversalTime(); elapsed_s = 900; outcome = 'killed'; watched = $true }
    Check 'record+datetime-started' (Get-RunRecordIssues -Record $_dt -LimitMinutes 15 -LastRunUtc $_t) `
          'last run was KILLED at 15m by its 15m limit; the watchdog stopped the payload tree (task-runs\kills.jsonl)'
    # -- WHERE THE PAYLOAD LIVES. The live action of Docker Disk Compaction as measured
    # 2026-09-20: owned by a tracked registrar, running a script in no checkout.
    # -Exists is pinned to TRUE for the location cases, so each one tests location alone.
    $R = 'C:\Users\op\source\repos'
    $yes = { param($p) $true }
    $no  = { param($p) $false }
    Check 'payload+outside' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'wscript.exe' 'C:\Users\op\tools\docker-maint\run-hidden.vbs')) `
          'runs C:\Users\op\tools\docker-maint\run-hidden.vbs, which is in no checkout - nothing merged reaches it'
    # ...and the shape its eleven siblings have, which must stay silent: both paths quoted, both inside
    Check 'payload+inside' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'wscript.exe' '//B //Nologo "C:\Users\op\source\repos\mcp\scripts\run-hidden.vbs" "C:\Users\op\source\repos\mcp\scripts\docker-maint\compact-docker-disk.ps1"')) ''
    # case does not move a path out of the tree
    Check 'payload+case' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'wscript.exe' '"c:\users\OP\Source\Repos\mcp\scripts\x.ps1"')) ''
    # a SIBLING directory sharing the prefix is outside -- the separator is part of the test
    Check 'payload+prefix-sibling' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'powershell.exe' '-File C:\Users\op\source\repos-old\x.ps1')) `
          'runs C:\Users\op\source\repos-old\x.ps1, which is in no checkout - nothing merged reaches it'
    # a runner inside and a script outside: only the outside one is named
    Check 'payload+mixed' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'wscript.exe' '"C:\Users\op\source\repos\mcp\scripts\run-hidden.vbs" "C:\Users\op\tools\x.ps1" -Quiet')) `
          'runs C:\Users\op\tools\x.ps1, which is in no checkout - nothing merged reaches it'
    # no drive-rooted script path at all is not a claim about anywhere
    Check 'payload+none' (Get-PayloadIssues -Root $R -Exists $no -Paths (Get-PayloadPaths 'powershell.exe' '-NoProfile -Command Get-Date')) ''
    # -- WHO OWNS A TASK (Get-TaskOwner): a values row, a $taskName assignment, a Register call
    $_own = @{
        'C:\r\scripts\tasks.json' = '{"tasks": [{"task_name": "a-daily", "description": "not b-daily"}]}'
        'C:\r\scripts\register-c-task.ps1' = "`$taskName = 'c-daily'`n# d-daily is quoted here, not registered"
    }
    Check 'owner+values-row' (Get-TaskOwner -Name 'a-daily' -Registrars $_own) 'C:\r\scripts\tasks.json'
    Check 'owner+values-mention-is-not-a-row' (Get-TaskOwner -Name 'b-daily' -Registrars $_own) ''
    Check 'owner+registrar' (Get-TaskOwner -Name 'c-daily' -Registrars $_own) 'C:\r\scripts\register-c-task.ps1'
    Check 'owner+comment-is-not-a-registration' (Get-TaskOwner -Name 'd-daily' -Registrars $_own) ''
    Check 'owner+regex-chars-are-literal' (Get-TaskOwner -Name 'a.daily' -Registrars $_own) ''
    # the run record's name: /run:<name> when the action has one (a shared payload), else the payload's
    Check 'runkey+named' (Get-RunKey '//B //Nologo "C:\k\scripts\run-hidden.vbs" /run:stack-scan-daily "C:\k\scripts\run-python-task.ps1" -Script C:\m\x.py' 'C:\k\scripts\run-python-task.ps1') 'stack-scan-daily'
    Check 'runkey+unnamed' (Get-RunKey '//B //Nologo "C:\k\scripts\run-hidden.vbs" "C:\m\scripts\doc-rot-sweep.ps1"' 'C:\m\scripts\doc-rot-sweep.ps1') 'doc-rot-sweep'
    Check 'runkey+not-inside-a-word' (Get-RunKey '"C:\k\run-hidden.vbs" "C:\m\x.ps1" -Note a/run:b' 'C:\m\x.ps1') 'x'
    # a .json argument is data, not a payload
    Check 'payload+json-arg' (Get-PayloadIssues -Root $R -Exists $no -Paths (Get-PayloadPaths 'x.exe' 'C:\Users\op\tools\conf.json')) ''
    # -- THE THREE SHAPES REVIEW FOUND THE LINE REGEX GOT WRONG (2026-09-21). An unquoted
    # interpreter path must not swallow the script after it...
    Check 'payload+unquoted-interpreter' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'C:\Python312\python.exe' 'C:\Users\op\source\repos\mcp\scripts\x.py')) ''
    Check 'payload+full-powershell-path' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' '-File C:\Users\op\source\repos\mcp\scripts\x.ps1')) ''
    # ...and an interpreter INSIDE the repo must not vouch for a script outside it
    Check 'payload+venv-interpreter-outside-script' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'C:\Users\op\source\repos\mcp\.venv\Scripts\python.exe' 'C:\Users\op\tools\outside.py')) `
          'runs C:\Users\op\tools\outside.py, which is in no checkout - nothing merged reaches it'
    # Execute is ONE path, spaces and all
    Check 'payload+execute-with-spaces' (Get-PayloadIssues -Root $R -Exists $yes -Paths (Get-PayloadPaths 'C:\Program Files\Thing\run.cmd' '')) `
          'runs C:\Program Files\Thing\run.cmd, which is in no checkout - nothing merged reaches it'
    # -- A PAYLOAD THAT DOES NOT EXIST. The deleted-worktree shape: inside $RepoRoot, so the
    # location test passes, and gone -- which for a tracked task would otherwise be a silent 1.
    Check 'payload+missing-inside' (Get-PayloadIssues -Root $R -Exists $no -Paths (Get-PayloadPaths 'wscript.exe' '//B //Nologo "C:\Users\op\source\repos\mcp\.claude\worktrees\gone\scripts\run-hidden.vbs"')) `
          'runs C:\Users\op\source\repos\mcp\.claude\worktrees\gone\scripts\run-hidden.vbs, which does NOT EXIST - it fails at its next firing, and a missing launcher exits 1, which reads as healthy for a tracked task'
    # missing AND outside says both: they are different repairs
    Check 'payload+missing-outside' (Get-PayloadIssues -Root $R -Exists $no -Paths (Get-PayloadPaths 'wscript.exe' 'C:\Users\op\tools\x.vbs')) `
          ('runs C:\Users\op\tools\x.vbs, which is in no checkout - nothing merged reaches it; ' +
           'runs C:\Users\op\tools\x.vbs, which does NOT EXIST - it fails at its next firing, and a missing launcher exits 1, which reads as healthy for a tracked task')
    # the default -Exists really reads the disk: this file exists, a made-up sibling does not
    Check 'payload+real-exists' (Get-PayloadIssues -Root (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) -Paths @($PSCommandPath)) ''
    Check 'payload+real-missing' ((Get-PayloadIssues -Root (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) -Paths @("$PSCommandPath.nope.ps1")) -join '' -match 'does NOT EXIST') 'True'
    # -- CAN THE TRIGGER FIRE. The fakes carry the LIVE property paths, nested exactly as the
    # scheduler returns them ($_.CimClass.CimClassName, $_.Repetition.Duration), and unset fields
    # default to $null rather than '' -- which is both what Get-ScheduledTask returns and the only
    # way the [string] casts in the rule are genuinely under test. A fake spelled flat would pass
    # here while the live path read nothing.
    function Trig($kind, $enabled, $end, $interval, $duration, $start = $null) {
        [pscustomobject]@{
            CimClass    = [pscustomobject]@{ CimClassName = $kind }
            Enabled     = $enabled
            EndBoundary = $end
            StartBoundary = $start
            Repetition  = [pscustomobject]@{ Interval = $interval; Duration = $duration }
        }
    }
    # THE LIVE HEALTHY SHAPES FIRST, because a rule that cannot stay silent is the one that gets
    # muted. Measured 2026-10-05 across the 23 triggers of the 13 tasks this audit claims: the
    # daily + logon catch-up pair that eleven of them carry...
    Check 'trigger+daily-logon-pair' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null),
          (Trig 'MSFT_TaskLogonTrigger' $true $null $null $null))) ''
    # ...and the repeating shape of fleet-refresh-watch, pr-reconcile-hourly and stale-proc-hourly:
    # an INTERVAL and no duration. This is the near-miss that would break every repeating detector
    # -- reading Repetition.Interval where the rule means Repetition.Duration.
    Check 'trigger+repeating-live' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskTimeTrigger' $true $null 'PT2M' $null))) ''
    # an unset field spelled '' rather than $null is the same state and must also stay silent
    Check 'trigger+unset-as-empty-string' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $true '' '' ''))) ''
    # -- AND NOW THE OTHER DIRECTION: each knob, one at a time.
    Check 'trigger+disabled' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $false $null $null $null))) `
          'trigger 1 (MSFT_TaskDailyTrigger) is DISABLED - it cannot fire, and the task still reads Ready'
    # an Enabled that does not read back at all is not evidence the trigger is on
    Check 'trigger+enabled-unreadable' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $null $null $null $null))) `
          'trigger 1 (MSFT_TaskDailyTrigger) is DISABLED - it cannot fire, and the task still reads Ready'
    # a PAST end boundary: already dark, and the task reads Ready
    Check 'trigger+expired' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $true '2026-09-01T07:45:00' $null $null))) `
          'trigger 1 (MSFT_TaskDailyTrigger) EXPIRES 2026-09-01T07:45:00 - after that it never fires again, and the task still reads Ready'
    # a FUTURE one is the same finding, reported now rather than on the day it goes dark. This is
    # the live HP Printer Health Monitor shape -- legitimate for a vendor, drift for ours, which
    # is the whole reason this rule is scoped to $OURS and not to all 224 tasks.
    Check 'trigger+expires-in-2040' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskTimeTrigger' $true '2040-01-01T12:00:00' $null $null))) `
          'trigger 1 (MSFT_TaskTimeTrigger) EXPIRES 2040-01-01T12:00:00 - after that it never fires again, and the task still reads Ready'
    # a repetition CUT SHORT while interval, kind and count all still match -- the shape every
    # other check in this estate passes
    Check 'trigger+duration' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskTimeTrigger' $true $null 'PT1H' 'PT1H'))) `
          'trigger 1 (MSFT_TaskTimeTrigger) STOPS REPEATING PT1H after its start boundary - no registrar sets a duration, and on a one-shot time trigger that ends the repeating for good'
    # all three on one trigger are three repairs, named separately
    Check 'trigger+three-faults' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskTimeTrigger' $false '2026-09-01T07:45:00' 'PT1H' 'PT30M'))) `
          ('trigger 1 (MSFT_TaskTimeTrigger) is DISABLED - it cannot fire, and the task still reads Ready; ' +
           'trigger 1 (MSFT_TaskTimeTrigger) EXPIRES 2026-09-01T07:45:00 - after that it never fires again, and the task still reads Ready; ' +
           'trigger 1 (MSFT_TaskTimeTrigger) STOPS REPEATING PT30M after its start boundary - no registrar sets a duration, and on a one-shot time trigger that ends the repeating for good')
    # THE SECOND TRIGGER IS THE ONE THAT GOES, which is the live risk: the logon catch-up exists
    # precisely because the daily slot can be missed, so an unticked catch-up is invisible until a
    # day the operator was logged off. The index must point at it and the healthy one stay unnamed.
    Check 'trigger+second-of-two' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null),
          (Trig 'MSFT_TaskLogonTrigger' $false $null $null $null))) `
          'trigger 2 (MSFT_TaskLogonTrigger) is DISABLED - it cannot fire, and the task still reads Ready'
    # -- NO TRIGGER AT ALL, in both spellings the scheduler produces. $t.Triggers is $null for 62
    # of this workstation's tasks, and `@($null)` has Count 1 holding $null: unguarded that reads
    # as one disabled trigger, a true-sounding finding naming a repair that does not apply.
    Check 'trigger+none-null' (Get-TriggerIssues -Triggers $null) `
          'declares NO trigger at all - nothing on a clock fires it, only a hand run'
    Check 'trigger+none-empty' (Get-TriggerIssues -Triggers @()) `
          'declares NO trigger at all - nothing on a clock fires it, only a hand run'
    # ...and a $null sitting BESIDE a real trigger is dropped, not counted as a fault
    Check 'trigger+null-beside-healthy' (Get-TriggerIssues -Triggers @(
          $null, (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null))) ''
    # -- THE CLOCK, both directions. The LIVE winter shape of a task registered in CDT: the
    # scheduler reads a stored 'Z' back with the local offset. Local time (no offset) is silent,
    # and so is a REPEATING trigger's UTC anchor -- its interval, not its hour, is the schedule.
    Check 'trigger+daily-utc-instant' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null '2026-09-20T07:30:00-06:00'))) `
          'trigger 1 (MSFT_TaskDailyTrigger) starts at 2026-09-20T07:30:00-06:00, a UTC instant - its local slot moves an hour at every DST change; re-run its registrar, which writes local time'
    Check 'trigger+weekly-z' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskWeeklyTrigger' $true $null $null $null '2026-12-06T14:30:00Z'))) `
          'trigger 1 (MSFT_TaskWeeklyTrigger) starts at 2026-12-06T14:30:00Z, a UTC instant - its local slot moves an hour at every DST change; re-run its registrar, which writes local time'
    Check 'trigger+daily-local' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null '2026-12-07T08:30:00'))) ''
    Check 'trigger+repeating-utc-anchor' (Get-TriggerIssues -Triggers @(
          (Trig 'MSFT_TaskTimeTrigger' $true $null 'PT1H' $null '2026-08-27T23:20:00-06:00'))) ''
    # ...and the registrar's -Check rule for the same thing (_registrar.ps1 Get-TaskClockDrift),
    # which also knows the slot the registrar meant
    Check 'clock: local and on time' ($null -eq (Get-TaskClockDrift (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null '2026-12-07T08:30:00') '08:30')) 'True'
    Check 'clock: utc instant is drift' ((Get-TaskClockDrift (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null '2026-09-20T07:30:00-06:00') '08:30') -match 'UTC instant') 'True'
    Check 'clock: wrong local slot is drift' (Get-TaskClockDrift (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null '2026-12-07T07:30:00') '08:30') 'it fires at 07:30 local, the registrar says 08:30'
    Check 'clock: an unreadable start is drift' ((Get-TaskClockDrift (Trig 'MSFT_TaskDailyTrigger' $true $null $null $null $null) '08:30') -match 'unreadable') 'True'
    # A repeating task's interval must already be running (_registrar.ps1 Get-TaskRepeatStartDrift):
    # the 2026-12-07 shape -- registered 00:08, anchored 08:35 the same day -- is a hole until 08:35.
    $_now = [datetime]::new(2026, 12, 7, 0, 8, 0)
    Check 'repeat start: anchored in the past is running' ($null -eq (Get-TaskRepeatStartDrift (Trig 'MSFT_TaskTimeTrigger' $true $null 'PT1H' $null '2026-12-06T08:35:00') $_now)) 'True'
    Check 'repeat start: anchored later today is a hole' (Get-TaskRepeatStartDrift (Trig 'MSFT_TaskTimeTrigger' $true $null 'PT1H' $null '2026-12-07T08:35:00') $_now) "its repetition does not start until 2026-12-07T08:35:00 -- nothing fires before then"
    Check 'repeat start: an unreadable start is drift' ((Get-TaskRepeatStartDrift (Trig 'MSFT_TaskTimeTrigger' $true $null 'PT1H' $null $null) $_now) -match 'unreadable') 'True'
    # ...and the registrar writes the past anchor: before -At it is yesterday's, after it today's,
    # at the same wall-clock slot (so Get-TaskClockDrift's HH:mm still reads current).
    $_today = [datetime]::Parse('08:35')
    Check 'repeat anchor: before -At is yesterday' (ConvertTo-TaskLocalBoundary '08:35' $_today.AddMinutes(-1)) ($_today.AddDays(-1).ToString("yyyy-MM-dd'T'HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture))
    Check 'repeat anchor: at -At is today' (ConvertTo-TaskLocalBoundary '08:35' $_today) ($_today.ToString("yyyy-MM-dd'T'HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture))
    Check 'repeat anchor: no -NotAfter keeps today (daily and weekly slots)' (ConvertTo-TaskLocalBoundary '08:35') ($_today.ToString("yyyy-MM-dd'T'HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture))
    # -- REGISTRAR DISCOVERY, both directions, against a real git repo: a tracked registrar at
    # any depth is found; an untracked one, a file in a worktree-shaped dir (.git is a FILE) and
    # a non-registrar are not; a repo git cannot list lands in .Failed, never silently empty.
    $rt = Join-Path ([IO.Path]::GetTempPath()) ('tra-st-' + [guid]::NewGuid().ToString('N'))
    try {
        $repoA = Join-Path $rt 'repo-a'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $repoA 'scripts\sub')
        Set-Content -LiteralPath (Join-Path $repoA 'scripts\sub\register-x-task.ps1') -Value 'x'
        Set-Content -LiteralPath (Join-Path $repoA 'install-y.ps1') -Value 'y'
        Set-Content -LiteralPath (Join-Path $repoA 'scripts\other.ps1') -Value 'o'
        # values files (register-tasks.ps1): at the root and nested, both found when tracked
        Set-Content -LiteralPath (Join-Path $repoA 'tasks.json') -Value '{}'
        Set-Content -LiteralPath (Join-Path $repoA 'scripts\tasks.json') -Value '{}'
        $null = Invoke-Native { git -C $repoA init -q }
        $null = Invoke-Native { git -C $repoA add -- . }
        Set-Content -LiteralPath (Join-Path $repoA 'scripts\register-untracked-task.ps1') -Value 'u'
        Set-Content -LiteralPath (Join-Path $repoA 'scripts\sub\tasks.json') -Value '{}'   # untracked: not found
        $wt = Join-Path $rt 'repo-a-wt'
        $null = New-Item -ItemType Directory -Force -Path $wt
        Set-Content -LiteralPath (Join-Path $wt '.git') -Value 'gitdir: elsewhere'
        Set-Content -LiteralPath (Join-Path $wt 'register-wt-task.ps1') -Value 'w'
        $broken = Join-Path $rt 'repo-broken'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $broken '.git')
        $r = Get-RegistrarFiles -Root $rt
        Check 'registrars: tracked at any depth, untracked/worktree/non-registrar left out' `
              ((@($r.Files | ForEach-Object { $_.Substring($rt.Length + 1) }) | Sort-Object) -join ',') `
              'repo-a\install-y.ps1,repo-a\scripts\sub\register-x-task.ps1,repo-a\scripts\tasks.json,repo-a\tasks.json'
        Check 'registrars: a repo git cannot list is named in .Failed' ($r.Failed -join ',') 'repo-broken'
        # ...and the caller REFUSES to judge on it, in each blind shape; a good scan passes.
        foreach ($case in @(
                @('failed repo', [pscustomobject]@{ Files = @('a'); Failed = @('repo-broken') }, @(), 'git could not list'),
                @('empty result', [pscustomobject]@{ Files = @(); Failed = @() }, @(), 'no registrar found'),
                @('unreadable file', [pscustomobject]@{ Files = @('a'); Failed = @() }, @('a'), 'could not read'),
                @('good scan', [pscustomobject]@{ Files = @('a'); Failed = @() }, @(), ''))) {
            $got = ''
            try { Assert-RegistrarScan -Found $case[1] -Unreadable $case[2] } catch { $got = $_.Exception.Message }
            Check "registrars: blind scan refuses ($($case[0]))" ([bool]($got -and $got -match [regex]::Escape($case[3])) -or (-not $case[3] -and -not $got)) 'True'
        }
    } finally {
        Remove-Item -LiteralPath $rt -Recurse -Force -ErrorAction SilentlyContinue
    }
    # -- THE CLAUDE DESKTOP SCHEDULER (_desktop_tasks.ps1) --
    $now = [datetime]::new(2026, 11, 11, 15, 0, 0, [DateTimeKind]::Utc)
    $decl = @([pscustomobject]@{ id = 'notion-radar-daily'; cron = '8 5 * * 2-6'; max_silence_h = 80 })
    $ok = [pscustomobject]@{ id = 'notion-radar-daily'; enabled = $true; cronExpression = '8 5 * * 2-6'
                             filePath = 'C:\x\SKILL.md'; lastRunAt = '2026-11-11T11:10:49.404Z'; createdAt = 1794364676748 }
    $yes = { param($p) $true }
    Check 'desktop: healthy declared task' (@(Get-DesktopTaskIssues -Declared $decl -Live @{ 'notion-radar-daily' = $ok } -NowUtc $now -FileExists $yes).Count) '0'
    # THE CASE: the task deleted from the app, as research-radar was for 8 days in October.
    Check 'desktop: deleted task' (@(Get-DesktopTaskIssues -Declared $decl -Live @{} -NowUtc $now -FileExists $yes)[0].issues) `
          'DELETED from the Claude desktop scheduler (declared in desktop-tasks.json)'
    $off = $ok.PSObject.Copy(); $off.enabled = $false
    Check 'desktop: disabled' (@(Get-DesktopTaskIssues -Declared $decl -Live @{ 'notion-radar-daily' = $off } -NowUtc $now -FileExists $yes)[0].issues) 'disabled'
    $drift = $ok.PSObject.Copy(); $drift.cronExpression = '8 5 * * 1'
    Check 'desktop: cron drift' (@(Get-DesktopTaskIssues -Declared $decl -Live @{ 'notion-radar-daily' = $drift } -NowUtc $now -FileExists $yes)[0].issues) `
          "schedule drift: live '8 5 * * 1' vs declared '8 5 * * 2-6'"
    Check 'desktop: SKILL.md gone' (@(Get-DesktopTaskIssues -Declared $decl -Live @{ 'notion-radar-daily' = $ok } -NowUtc $now -FileExists { param($p) $false })[0].issues) `
          'SKILL.md missing at C:\x\SKILL.md'
    # Silent past its bound (the app closed): 2026-11-07 11:10 -> 11-11 15:00 is ~100h > 80h. Both
    # timestamp shapes: the string 5.1 sees and the [datetime] pwsh 7's ConvertFrom-Json makes.
    foreach ($v in @('2026-11-07T11:10:49.404Z', [datetime]::new(2026, 11, 7, 11, 10, 49, [DateTimeKind]::Utc))) {
        $old = $ok.PSObject.Copy(); $old.lastRunAt = $v
        Check "desktop: silent past bound ($($v.GetType().Name))" (@(Get-DesktopTaskIssues -Declared $decl -Live @{ 'notion-radar-daily' = $old } -NowUtc $now -FileExists $yes)[0].issues) `
              'has not fired in 100h (declared max 80h) - a desktop task only fires while the Claude app is open'
    }
    # Never fired yet: judged from createdAt (2026-11-10 21:57Z), ~17h, inside the bound.
    $new = $ok.PSObject.Copy(); $new.lastRunAt = $null
    Check 'desktop: new task judged from createdAt' (@(Get-DesktopTaskIssues -Declared $decl -Live @{ 'notion-radar-daily' = $new } -NowUtc $now -FileExists $yes).Count) '0'
    # An undeclared recurring task is untracked; an undeclared one-shot or disabled one is not.
    $stray = [pscustomobject]@{ id = 'stray'; enabled = $true; cronExpression = '0 1 * * *'; lastRunAt = $null }
    $shot = [pscustomobject]@{ id = 'shot'; enabled = $true; fireAt = 1; cronExpression = $null }
    $r = @(Get-DesktopTaskIssues -Declared $decl -Live @{ 'notion-radar-daily' = $ok; stray = $stray; shot = $shot } -NowUtc $now -FileExists $yes)
    Check 'desktop: undeclared recurring task is untracked' (($r | ForEach-Object { "$($_.task)|$($_.registrar)" }) -join ',') 'desktop:stray|'
    # A registry that cannot be found THROWS (cannot_scan), never reads as "every task deleted".
    $got = ''; try { $null = Read-DesktopTaskRegistry -Glob (Join-Path $env:TEMP 'no-such-dir-*\scheduled-tasks.json') } catch { $got = $_.Exception.Message }
    Check 'desktop: missing registry throws' ([bool]($got -match 'no Claude desktop scheduled-tasks.json')) 'True'
    foreach ($f in $fails) { Write-Output "  SELFTEST FAIL: $f" }
    Write-Output ("task-registry: selftest " + $(if ($fails) { 'FAILED' } else {
        "OK ($script:checks cases; exit 1 from a tracked detector is not a failure, from an " +
        'untracked task it is; a refused firing is judged against the task''s OWN ExecutionTimeLimit; ' +
        'and exposure is DERIVED from the service key ACL, where anything not in the ELEVATED ' +
        'set counts as exposure; a task running a script outside every checkout is a finding; ' +
        'and a trigger that cannot fire -- unticked, expired or cut short -- is a finding even ' +
        'though the task reads Ready, while no trigger at all says so in its own words; and a declared ' +
        'Claude desktop task that is deleted, disabled, re-scheduled or silent is a finding)' }))
    exit $(if ($fails) { 1 } else { 0 })
}

# A CREDENTIAL ON A COMMAND LINE IS READABLE BY ANY LOCAL USER. A service's ImagePath lives
# in HKLM\SYSTEM\CurrentControlSet\Services, which Users can read, and `sc qc`
# needs no elevation; a scheduled task's arguments are equally readable. Found 2026-08-28:
# the Windows Cloudflared service carries its tunnel token inline, so the credential that
# fronts the whole estate is exposed to anything running as the user.
#
# ONE INSTANCE TODAY, and the detector still earns its place: the point is that the SECOND
# one is caught the day it appears, not weeks later during an audit.
#
# NOTHING IS EVER PRINTED but the unit's NAME. A checker that echoes the secret to prove it
# found a secret has moved that secret into a log file and a terminal transcript.
$CRED_PAT = '(?i)(--token|token=|password=|passwd=|apikey|api_key|secret=|Bearer\s+[A-Za-z0-9._-]{20,}|eyJ[A-Za-z0-9._-]{30,})'

# WHO CAN ACTUALLY READ IT. The message used to say 'readable by any local user' as a
# property of the class. For the one live hit that is true and was derived by hand into
# docs/RUNBOOK-workstation-cloudflared-token.md -- BUILTIN\Users and ALL APPLICATION
# PACKAGES both hold ReadKey. But this detector exists for the SECOND instance, and there
# the severity depends on the ACL: a service key hardened to admins-only is a different
# finding from one any sandboxed AppContainer can read. Asserting the worse case for both
# overstates one; assuming the better case hides the other.
#
# THREE STATES, and 'could not look' is one of them -- an unreadable ACL must not silently
# pick an answer. Still never prints a value: principal NAMES only.
function Get-ServiceKeyReaders {
    param([string]$Name)
    # Read-only, and the VALUE is never touched -- only the key's ACL.
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    try {
        $acl = Get-Acl -Path $key -ErrorAction Stop
    } catch {
        return @{ Readable = $false; Principals = @() }
    }
    # A BIT TEST, NOT A REGEX OVER A FLAGS ENUM. `RegistryRights` stringifies to its named
    # members only when the value happens to be one; an unmapped combination prints as a bare
    # number and matched none of `ReadKey|QueryValues|FullControl`, which would have emptied
    # this list and -- before the guard above -- read as a hardened key.
    #
    # KEY_QUERY_VALUE is the one bit that matters: reading the ImagePath value is exactly what
    # exposes the credential, and ReadKey and FullControl both contain it. Measured 2026-09-17 on
    # the live Cloudflared key: all six read-granting ACEs carry it (0x20019 / 0xF003F).
    $QV = [System.Security.AccessControl.RegistryRights]::QueryValues.value__
    $who = @($acl.Access | Where-Object {
        $_.AccessControlType -eq 'Allow' -and ($_.RegistryRights.value__ -band $QV) -ne 0
    } | ForEach-Object { [string]$_.IdentityReference } | Sort-Object -Unique)
    return @{ Readable = $true; Principals = $who }
}

function Get-Findings {
    $tasks = Get-ScheduledTask -ErrorAction Stop | Where-Object {
        $a = ($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' '
        $a -match $OURS
    }

    # THE REGISTRARS, read once. A task is "reproducible" when some register-*.ps1 names it --
    # that is the file that could recreate it after a rebuild.
    $registrars = @{}
    $found = Get-RegistrarFiles -Root $RepoRoot
    $unreadable = @()
    foreach ($f in $found.Files) {
        try { $registrars[$f] = Get-Content -LiteralPath $f -Raw -ErrorAction Stop } catch { $unreadable += $f }
    }
    Assert-RegistrarScan -Found $found -Unreadable $unreadable

    $out = @()
    # run-hidden-watch.ps1's crash log, read once; Get-RunRecordIssues matches each line by nonce
    $watchErrors = @()
    $_wel = Join-Path $RunsDir 'watch-errors.log'
    if (Test-Path -LiteralPath $_wel) { try { $watchErrors = @(Get-Content -LiteralPath $_wel -Tail 500) } catch { } }
    foreach ($t in $tasks) {
        $name = $t.TaskName
        # A MENTION IS NOT A REGISTRATION, and a plain substring match proved it. The first run
        # reported `fleet-collect-daily` as reproducible because register-doc-rot-task.ps1
        # QUOTES it in a comment -- as the estate's canonical example of a task registered by
        # hand with no source. The detector was silenced by the very sentence describing the
        # defect, and it hid the one task everyone already knew about.
        #
        # So ownership requires the name to appear in a registering CONTEXT: assigned to
        # $taskName (this repo's convention) or handed to a Register/Set-ScheduledTask call.
        $owner = Get-TaskOwner -Name $name -Registrars $registrars
        $info = $null
        try { $info = Get-ScheduledTaskInfo -TaskName $name -TaskPath $t.TaskPath -ErrorAction Stop } catch { }

        # THE RUNNING INSTANCE'S AGE, and the bound to judge it against. For a Running task
        # LastRunTime is when the live instance started, so now - LastRunTime is its age; both
        # come from the scheduler in LOCAL time, which is the comparison that is safe to make
        # (comparing a local clock to a remote one is how a 7-minute process read as 95).
        # ExecutionTimeLimit is an ISO-8601 duration on the settings object, or absent.
        $runMin = if ($info -and $info.LastRunTime -and $t.State -eq 'Running') {
                      ((Get-Date) - $info.LastRunTime).TotalMinutes } else { 0 }
        $limMin = 0
        if ($t.Settings.ExecutionTimeLimit) {
            try { $limMin = ([System.Xml.XmlConvert]::ToTimeSpan([string]$t.Settings.ExecutionTimeLimit)).TotalMinutes }
            catch { $limMin = 0 }
        }

        $issues = @(Get-TaskIssues -Owner $owner -HasInfo ([bool]$info) `
                                 -LastResult $(if ($info) { $info.LastTaskResult } else { 0 }) `
                                 -State ([string]$t.State) `
                                 -RunningMinutes $runMin -LimitMinutes $limMin)
        # Passed RAW, exactly as the scheduler returned them, including the $null that a
        # trigger-less task yields -- the rule owns that case and says so in its own words.
        $issues += @(Get-TriggerIssues -Triggers $t.Triggers)
        foreach ($act in @($t.Actions)) {
            $_paths = @(Get-PayloadPaths $act.Execute $act.Arguments)
            $issues += @(Get-PayloadIssues -Root $RepoRoot -Paths $_paths)
            # the launcher's record for this task's payload (the first .ps1 after run-hidden.vbs),
            # named by the task's /run:<name> when it has one (run-python-task.ps1 is ONE
            # payload shared by many tasks, so its records are per run name), else the payload's
            # base name. Get-RunKey owns the rule; the selftest holds both forms.
            $_ps1 = @($_paths | Where-Object { $_ -match '(?i)\.ps1$' }) | Select-Object -First 1
            if ($owner -and $_ps1 -and ($_paths -match '(?i)run-hidden\.vbs$')) {
                $_key = Get-RunKey $act.Arguments $_ps1
                $_rf = Join-Path $RunsDir ($_key + '.json')
                $_rec = $null
                if (Test-Path -LiteralPath $_rf) { try { $_rec = Get-Content -LiteralPath $_rf -Raw | ConvertFrom-Json } catch { } }
                if ($_rec -and $_rec.payload -eq $_ps1) {
                    $_armed = [bool]($_rec.nonce -and (Test-Path -LiteralPath (Join-Path $RunsDir (
                        '{0}.{1}.watch' -f $_key, $_rec.nonce))))
                    $issues += @(Get-RunRecordIssues -Record $_rec -LimitMinutes $limMin -State ([string]$t.State) -WatchErrors $watchErrors -Armed $_armed `
                        -LastRunUtc $(if ($info -and $info.LastRunTime) { $info.LastRunTime.ToUniversalTime() } else { [datetime]::MinValue }))
                }
            }
        }
        if (-not $issues) { continue }

        $out += [pscustomobject]@{
            task       = ($t.TaskPath + $name).Replace('\\', '\')
            state      = [string]$t.State
            registrar  = if ($owner) { Split-Path $owner -Leaf } else { $null }
            last_run   = if ($info -and $info.LastRunTime) { $info.LastRunTime.ToString('yyyy-MM-dd HH:mm') } else { '(never)' }
            last_result= if ($info) { $info.LastTaskResult } else { $null }
            issues     = ($issues -join '; ')
        }
    }
    # Services are not scheduled tasks, but they are the same QUESTION: configuration that
    # runs unattended and can hide a credential. Reported through the same list so one
    # status file covers the workstation rather than two.
    foreach ($sv in (Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
                     Where-Object { $_.PathName -match $CRED_PAT })) {
        $out += [pscustomobject]@{
            task        = "service:$($sv.Name)"
            state       = [string]$sv.State
            registrar   = $null
            last_run    = '(service)'
            last_result = $null
            issues      = $(
                $e = Get-ServiceKeyReaders -Name $sv.Name
                Get-CredExposure -ReadPrincipals $e.Principals -AclReadable $e.Readable
            )
        }
    }

    # AUTO-START SERVICES RUNNING FROM UNMANAGED LOCATIONS. A service set to Auto whose
    # binary sits outside Windows and Program Files was installed by something ad-hoc, and
    # nothing in any repo describes it. Measured 2026-08-28: exactly ONE on this machine --
    # a self-hosted GitHub Actions runner that executes workflow YAML from a repository, at
    # boot, unattended. That is remote code execution as a permanent service, and no file in
    # 32 checkouts mentions it.
    #
    # A precise class, not a dragnet: one hit out of 87 auto-start services, because the
    # location filter excludes everything a normal installer does.
    foreach ($sv in (Get-CimInstance Win32_Service -Filter "StartMode='Auto'" -ErrorAction SilentlyContinue |
                     Where-Object { $_.PathName -notmatch '(?i)C:\\Windows|Program Files|ProgramData\\Microsoft' })) {
        if ($out | Where-Object { $_.task -eq "service:$($sv.Name)" }) { continue }
        $out += [pscustomobject]@{
            task        = "service:$($sv.Name)"
            state       = [string]$sv.State
            registrar   = $null
            last_run    = '(service)'
            last_result = $null
            issues      = "auto-starts from an unmanaged location as $($sv.StartName)"
        }
    }

    # THE CLAUDE DESKTOP SCHEDULER (2026-11-11): the second scheduler on this machine. A missing
    # or unparseable registry THROWS into the caller's cannot_scan, never reads as "no tasks".
    if ($DesktopTaskDecl) { $out += @(Get-DesktopTaskFindings -Glob $DesktopTaskGlob -DeclFile $DesktopTaskDecl) }

    ,($out | Sort-Object -Property @{Expression = { if ($_.registrar) { 1 } else { 0 } } }, task)
}

function Write-StatusFile([System.Collections.Specialized.OrderedDictionary]$Obj) {
    $d = Split-Path -Parent $StatusFile
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force $d | Out-Null }
    # .NET, not Out-File: PowerShell redirection has emitted a BOM here before and it breaks json.load.
    [System.IO.File]::WriteAllText($StatusFile, ($Obj | ConvertTo-Json -Depth 5),
        (New-Object System.Text.UTF8Encoding($false)))
}

try { $findings = Get-Findings } catch {
    # THE REASON MUST OUTLIVE THE RUN, AND IT DID NOT. Measured 2026-09-18: the 07:45 firing of
    # task-registry-daily exited 2 and the reason was unrecoverable, because BOTH channels that
    # could have carried it were closed on exactly this path:
    #
    #   1. the message was inside `if (-not $Quiet)`, and the scheduled action passes -Quiet --
    #      so the diagnostic existed only in the mode a human runs, never in the mode the machine
    #      runs. A failure reason is not chatter; it goes to STDERR regardless of -Quiet.
    #   2. the status file was written AFTER this catch, so a crashed run left the LAST GOOD
    #      result on disk with its old timestamp. session_handoff's DARK rule only fires at 72h,
    #      so for three days the brief would render a stale success as current and say nothing.
    #      That is a check whose success state is indistinguishable from its blind state.
    #
    # A crashed detector must not exit 0 -- this already exited 2, which was right -- but it must
    # also SAY SO somewhere a later reader can find. `state = cannot_scan` with a fresh stamp is
    # the honest record: the run happened (so it is not DARK) and it could not look (so it is not
    # clean). count/untracked are null rather than 0, because a stale count under a fresh
    # timestamp would be the worse lie.
    $msg = "$($_.Exception.GetType().Name): $($_.Exception.Message)"
    [Console]::Error.WriteLine("task-registry: CANNOT SCAN -- $msg")
    Write-StatusFile ([ordered]@{
        checked_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        state      = 'cannot_scan'
        error      = $msg
        count      = $null
        untracked  = $null
        detail     = @()
    })
    exit 2
}

$untracked = @($findings | Where-Object { -not $_.registrar })
$obj = [ordered]@{
    checked_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    state      = 'ok'
    count      = @($findings).Count
    untracked  = @($untracked).Count
    desktop_judged = [bool]$DesktopTaskDecl
    detail     = @($findings) | Select-Object -First 12
}
Write-StatusFile $obj

if (-not $Quiet) {
    if (@($findings).Count -eq 0) { Write-Output 'task-registry: clean (every project task is reproducible and healthy)' }
    else {
        Write-Output "task-registry: $(@($findings).Count) finding(s), $(@($untracked).Count) with no registrar"
        foreach ($f in $findings) {
            Write-Output ("  {0,-42} {1,-9} {2,-24} {3}" -f $f.task, $f.state,
                          $(if ($f.registrar) { $f.registrar } else { 'NO REGISTRAR' }), $f.issues)
        }
    }
}
exit ([int](@($findings).Count -gt 0))
