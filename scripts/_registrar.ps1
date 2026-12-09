# _registrar.ps1 -- Invoke-TaskRegistrar, the ONE body behind every register-*-task.ps1 a consumer writes.
#
# A consumer outside this repo loads it from its pinned kit checkout (its own load line names the
# kit root); the hidden runner is THIS checkout's run-hidden.vbs, so a task's action names the kit.
#
# LOAD IT WITH THIS LINE (the same fail-closed shape as _native.ps1's):
#
#     try { . (Join-Path $PSScriptRoot '_registrar.ps1'); $null = Get-Command Invoke-TaskRegistrar -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _registrar.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
#
# WHY IT EXISTS. Eleven registrars were written by copying the nearest sibling, and every lesson
# below -- the worktree guard, the logon catch-up, the duration comparison, the trigger-state
# filter -- reached them by script, one file at a time, with the registrar lint R3-R6 existing
# only to catch the twelfth copy that did not get it. ~75% of each file was this body. Now the
# body is written once and a registrar is its parameters: task name, payload, schedule, the
# -Check sentence, the Description, and whatever it must prove before it is scheduled.
# the registrar lint audits THIS file for R3-R6 and each registrar for R1, R2 and the one
# schedule parameter (-LogonDelay or -Repetition) that decides which half of R4/R5 applies.
#
# WINDOW STYLE: wscript.exe via run-hidden.vbs, never powershell.exe directly. A scheduled task
# whose action is powershell.exe flashes a console every run even with -WindowStyle Hidden,
# because the console host is allocated BEFORE PowerShell parses its arguments.
#
# EXIT CODES are this family's contract: 0 = registered/current, 1 = not registered or drifted
# (the FINDINGS code), 2 = refused or could not look. `exit` inside these functions ends the
# calling registrar, exactly as the inline copies did.
#
# Only function definitions below, plus the one load line Invoke-Native requires at top level
# (native-call-lint.ps1 N3). Top-level code here runs in every CALLER'S scope when dot-sourced.
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }

function Assert-TaskCatchUp {
    # -Check for a task that fires once a day or less: 1 scheduled + 1 logon catch-up trigger.
    # Kind 'repeating' is the same pair for a REPEATING task that also catches up at logon
    # (-Repetition with -LogonDelay): its scheduled trigger is the -Once time trigger the
    # repetition hangs off, and Assert-TaskRepetition reads the interval separately.
    param($existing, [string]$taskName, [string]$Delay, [string]$Kind, [string]$At = '')
    # the registrar lint R4 reads the delay by THIS name.
    $expectedLogonDelay = $Delay
    # THE TRIGGERS ARE THE PAYLOAD, SO -Check HAS TO READ THEM.
    #
    # -Check once compared the ACTION and nothing else, and a trigger-only rollout does not
    # change the action -- so a task that never received the logon catch-up reported
    # "registered and current". Measured on FOUR live tasks. The apply step is a manual run of
    # each registrar and -Check is the only thing that says whether it landed, so a check blind
    # to the payload certifies a rollout it cannot see.
    #
    # THE DELAY IS A DURATION, SO IT IS COMPARED AS ONE. New-ScheduledTaskTrigger canonicalises a
    # TimeSpan it converts (60 minutes reads back PT1H, 120 seconds PT2M -- measured in memory),
    # while a string assigned to .Delay is kept verbatim in memory, and whether the service
    # re-spells it on store would take a registration to measure. A duration comparison is right
    # either way: 'PT60M' against a stored PT1H is the same delay, which a string -ne would call
    # DRIFTED forever on a task registered correctly. An EMPTY delay reads DRIFTED rather than
    # throwing: ToTimeSpan('') raises, and under EAP='Stop' that exits 1 with a stack trace in
    # place of this message.
    $_wantDelay = [System.Xml.XmlConvert]::ToTimeSpan($expectedLogonDelay)
    $_schedClass = switch ($Kind) {
        'weekly'    { 'MSFT_TaskWeeklyTrigger' }
        'repeating' { 'MSFT_TaskTimeTrigger' }
        default     { 'MSFT_TaskDailyTrigger' }
    }
    $_sched = @($existing.Triggers | Where-Object { $_.CimClass.CimClassName -eq $_schedClass })
    $_catch = @($existing.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
    if ($_sched.Count -ne 1 -or $_catch.Count -ne 1 -or -not [string]$_catch[0].Delay -or
        [System.Xml.XmlConvert]::ToTimeSpan([string]$_catch[0].Delay) -ne $_wantDelay) {
        Write-Output "CHECK: $taskName is registered but its TRIGGERS have DRIFTED"
        Write-Output "  expected: 1 $Kind + 1 logon catch-up (delay $expectedLogonDelay)"
        $_have = ($existing.Triggers | ForEach-Object {
            $_.CimClass.CimClassName + $(if ($_.Delay) { " delay=$($_.Delay)" }) }) -join ', '
        if (-not $_have) { $_have = "(none)" }
        Write-Output "  actual:   $_have"
        Write-Output "  without the catch-up it goes dark whenever its slot falls before logon"
        exit 1
    }
    # THE CLOCK IS PART OF THE SCHEDULE (Get-TaskClockDrift, below). Daily and weekly only: a
    # repeating task's start is an anchor for its interval, not a slot anyone orders work around.
    if ($At -and $Kind -ne 'repeating') {
        $_clock = Get-TaskClockDrift $_sched[0] $At
        if ($_clock) {
            Write-Output "CHECK: $taskName is registered but its CLOCK has DRIFTED -- $_clock"
            Write-Output "  re-run this registrar: it writes the slot as local time"
            exit 1
        }
    }
    # A TRIGGER CAN BE OFF WHILE ITS TASK IS READY. Everything above reads a trigger's kind,
    # count and delay and never whether it can FIRE: a trigger unticked in Task Scheduler
    # (Enabled) or given an end date (Expire) leaves the task Ready, so -Check printed
    # "registered and current" for a task that would never run again. Measured 2026-09-21 on
    # all 22 triggers of the 12 live registrar tasks: every one Enabled, none with an
    # EndBoundary. No registrar sets one, so ANY end boundary is drift -- a past one has
    # expired, a future one is the date the detector goes dark. -ne $true and not -eq $false:
    # an Enabled that does not read back is not evidence the trigger is on.
    # [string] IS LOAD-BEARING: an unset EndBoundary or Duration reads back $null, not '', and
    # `$null -ne ''` is True -- uncast, this fires on every healthy trigger (measured on the
    # live tasks). the registrar lint R6 requires the cast.
    $_off = @($existing.Triggers | Where-Object {
        $_.Enabled -ne $true -or [string]$_.EndBoundary -ne '' })
    if ($_off.Count -ne 0) {
        Write-Output "CHECK: $taskName is registered but a TRIGGER is DISABLED or set to EXPIRE"
        Write-Output "  expected: every trigger enabled, with no end boundary"
        $_have = ($_off | ForEach-Object {
            $_.CimClass.CimClassName + " enabled=$($_.Enabled)" + $(if ($_.EndBoundary) { " ends=$($_.EndBoundary)" }) }) -join ', '
        Write-Output "  actual:   $_have"
        exit 1
    }
}

function Assert-TaskRepetition {
    # -Check for a task that REPEATS: the interval is the whole schedule, so -Check has to see it.
    # Repeating tasks are R4-exempt (another slot comes within the hour, so no logon catch-up),
    # and that exemption once bought them an unverified trigger: an interval hand-edited in Task
    # Scheduler, or a repetition dropped altogether, printed "registered and current".
    param($existing, [string]$taskName, [string]$Interval)
    # the registrar lint R5 reads the interval by THIS name.
    $expectedRepetition = $Interval
    # COMPARED AS A DURATION, NOT A STRING. The interval is handed to New-ScheduledTaskTrigger as
    # a TimeSpan, and the cmdlet re-spells it canonically -- 'PT60M' comes back PT1H, 'PT120S'
    # comes back PT2M -- so a string -eq made -Check red forever on a task it had just registered
    # correctly, the moment anyone wrote a non-canonical literal. Measured 2026-09-21.
    $_want = [System.Xml.XmlConvert]::ToTimeSpan($expectedRepetition)
    $_rep = @($existing.Triggers | Where-Object {
        # An empty interval is not a repetition; ToTimeSpan('') would throw, and under
        # EAP='Stop' a throw here exits 1 with a stack trace in place of the CHECK message.
        # The live property is read INSIDE the conversion, not through a local, so the lint
        # (R5) can tell this apart from converting the expected value and comparing it to itself.
        [string]$_.Repetition.Interval -and
        ([System.Xml.XmlConvert]::ToTimeSpan([string]$_.Repetition.Interval) -eq $_want) })
    if ($_rep.Count -ne 1) {
        Write-Output "CHECK: $taskName is registered but its REPETITION has DRIFTED"
        Write-Output "  expected: 1 trigger repeating every $expectedRepetition"
        $_have = ($existing.Triggers | ForEach-Object {
            $_.CimClass.CimClassName + $(if ($_.Repetition.Interval) { " every=$($_.Repetition.Interval)" }) }) -join ', '
        if (-not $_have) { $_have = "(none)" }
        Write-Output "  actual:   $_have"
        exit 1
    }
    # A TRIGGER CAN BE OFF WHILE ITS TASK IS READY -- see Assert-TaskCatchUp -- and a repeating
    # one has a third way: a repetition DURATION ("for a duration of") stops the repeating that
    # long after the start boundary, so a short one means it has ALREADY stopped while every
    # field above still matches. Measured 2026-09-21: both live repetitions have no Duration,
    # which Task Scheduler reads as indefinite, and no registrar sets one, so any is drift.
    $_off = @($existing.Triggers | Where-Object {
        $_.Enabled -ne $true -or [string]$_.EndBoundary -ne '' -or [string]$_.Repetition.Duration -ne '' })
    if ($_off.Count -ne 0) {
        Write-Output "CHECK: $taskName is registered but a TRIGGER is DISABLED or set to STOP"
        Write-Output "  expected: every trigger enabled, with no end boundary, repeating indefinitely"
        $_have = ($_off | ForEach-Object {
            $_.CimClass.CimClassName + " enabled=$($_.Enabled)" + $(if ($_.EndBoundary) { " ends=$($_.EndBoundary)" }) +
            $(if ($_.Repetition.Duration) { " for=$($_.Repetition.Duration)" }) }) -join ', '
        Write-Output "  actual:   $_have"
        exit 1
    }
}

function Get-TaskSettingsDrift {
    # $null when a task's live settings carry the registrar's time limit and priority, else what
    # differs. -Check compared only the action until 2026-12-03, so a limit or priority changed by
    # hand (or left by an older registrar) read as current while the run it governs was killed
    # every day. The limit is compared as a DURATION: the scheduler stores 60 minutes as PT1H. An
    # unreadable limit is drift, never a pass. Pure, so a consumer task audit's selftest can pin it.
    param($Settings, [int]$TimeLimitMinutes, [int]$Priority)
    $live = $null
    try { $live = [Xml.XmlConvert]::ToTimeSpan([string]$Settings.ExecutionTimeLimit) } catch { $live = $null }
    if ($null -ne $live -and $live -eq (New-TimeSpan -Minutes $TimeLimitMinutes) -and $Settings.Priority -eq $Priority) {
        return $null
    }
    return ("expected limit PT$($TimeLimitMinutes)M priority $Priority, " +
            "live limit '$($Settings.ExecutionTimeLimit)' priority $($Settings.Priority)")
}

# A CLOCK SLOT IS LOCAL WALL TIME, AND New-ScheduledTaskTrigger DOES NOT WRITE ONE (2026-12-06).
# PS 5.1's `New-ScheduledTaskTrigger -Daily -At '08:30'` stores StartBoundary as a UTC INSTANT
# ('2026-12-06T14:30:00Z'), which Task Scheduler reads as "synchronize across time zones": the
# trigger fires at that fixed UTC time forever, so its LOCAL slot moves an hour at every DST
# change. Measured on a live workstation: every daily task registered before 2026-11-01 (CDT) fired
# an hour EARLY all winter -- one at 07:30, not 08:30, so it ran BEFORE the 08:00 job its header
# says it follows (and was killed at its 15m limit on 12-05), and another at 15:15 against a 16:15
# chosen to land after the 15:00 data it reads.
# -Check compared kind, count, delay and enabled -- never the clock -- so every one read current.
# An offset-free StartBoundary is local time and follows DST, which is what -At always meant.
#
# A REPEATING TASK'S ANCHOR IS ALREADY PAST (2026-12-09). Its schedule is ONE -Once trigger at -At
# that repeats; nothing fires before that start. Anchored at TODAY's -At, a registration made
# before -At on the clock silenced the task until then: an hourly task at 08:35, re-registered at
# 00:08 local, ran its test run and then nothing for 8h27m on a workstation that was up and logged
# on (the consumer's staleness alert on that task's output paged for it). -NotAfter anchors the
# most recent -At at or before that instant (yesterday's when today's is still ahead), so the
# interval is already running; the slot -- and Get-TaskClockDrift's HH:mm -- are unchanged.
# Get-TaskRepeatStartDrift is the -Check side: a repeating start still in the future is drift.
function ConvertTo-TaskLocalBoundary([string]$At, $NotAfter = $null) {
    # today at -At, local, no offset: the form Task Scheduler reads as wall-clock time
    $t = [datetime]::Parse($At)
    if ($null -ne $NotAfter -and $t -gt [datetime]$NotAfter) { $t = $t.AddDays(-1) }
    return $t.ToString("yyyy-MM-dd'T'HH:mm:ss", [Globalization.CultureInfo]::InvariantCulture)
}

function Get-TaskRepeatStartDrift {
    # $null when a repeating trigger's start is at or before $Now (its interval is running), else
    # what differs. Pure (the audit's selftest pins it). An unreadable start is drift, never a pass.
    param($Trigger, [datetime]$Now)
    $sb = [string]$Trigger.StartBoundary
    $start = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeLocal
    if (-not [datetime]::TryParse($sb, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$start)) {
        return "its start '$sb' is unreadable"
    }
    if ($sb -match '(Z|[+-]\d\d:\d\d)$') { $start = $start.ToLocalTime() }
    if ($start -gt $Now) {
        return "its repetition does not start until $sb -- nothing fires before then"
    }
    return $null
}

function Get-TaskClockDrift {
    # $null when a scheduled trigger fires at -At LOCAL time and follows DST, else what differs.
    # Pure (a consumer task audit's selftest can pin it). An unreadable start is drift, never a pass.
    param($Trigger, [string]$At)
    $sb = [string]$Trigger.StartBoundary
    if ($sb -match '(Z|[+-]\d\d:\d\d)$') {
        return "its start '$sb' is a UTC instant (synchronized across time zones), so its local slot moves an hour at every DST change"
    }
    if ($sb -notmatch '^\d{4}-\d\d-\d\dT(\d\d):(\d\d)') { return "its start '$sb' is unreadable" }
    $have = "$($Matches[1]):$($Matches[2])"
    $want = ([datetime]::Parse($At)).ToString('HH:mm', [Globalization.CultureInfo]::InvariantCulture)
    if ($have -ne $want) { return "it fires at $have local, the registrar says $want" }
    return $null
}

function Invoke-TaskRegistrar {
    # Register, -Check or -Remove one hidden wscript task that runs $Payload.
    #
    # THREE SCHEDULES, chosen by which of -LogonDelay / -Repetition is passed:
    #   -LogonDelay alone   fires once a day (weekly with -DaysOfWeek) plus a logon catch-up;
    #   -Repetition alone   repeats from -At;
    #   BOTH                repeats from -At AND fires at logon after the delay. For a task whose
    #                       job is to run BEFORE the others' logon catch-ups (checkout-sync: the
    #                       code the daily detectors catch up with must already be current), so
    #                       its delay is shorter than every daily task's.
    # No default parameter set, so passing neither is a binding error, never a silent fourth.
    #
    # -Preflight runs before registration only (never for -Check/-Remove); -TestRun then runs the
    # payload once with its arguments and refuses to schedule it if it exits above 1.
    #
    # A PYTHON DETECTOR needs no payload file of its own: -PythonScript (with -PythonUnchecked, the
    # words for what goes unchecked when it cannot run, and -PythonArgs) makes the payload this
    # kit's run-python-task.ps1 and the task's arguments carry the script. The run is NAMED after
    # the task (run-hidden.vbs /run:<task>), because a shared payload's records would otherwise
    # overwrite each other. -KitPinFile (default: the caller's $McpKitPinFile, when it set one) is
    # handed to run-python-task.ps1, which refuses to run (exit 2) from a kit checkout that is not
    # the consumer's pin -- the drift no other check sees at run time.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TaskName,
        [string]$Payload,
        [string[]]$PayloadArgs = @(),
        [string]$PythonScript,
        [string[]]$PythonArgs = @(),
        [string]$PythonUnchecked,
        [string]$PythonProject,
        [string]$KitPinFile,
        [string[]]$Requires = @(),
        [Parameter(Mandatory)][string]$At,
        [Parameter(Mandatory, ParameterSetName = 'Daily')]
        [Parameter(Mandatory, ParameterSetName = 'RepeatingCatchUp')][string]$LogonDelay,
        [Parameter(ParameterSetName = 'Daily')][string]$DaysOfWeek,
        [Parameter(Mandatory, ParameterSetName = 'Repeating')]
        [Parameter(Mandatory, ParameterSetName = 'RepeatingCatchUp')][string]$Repetition,
        [Parameter(Mandatory)][int]$TimeLimitMinutes,
        # TASK SCHEDULER'S PRIORITY, 0-10. Its default 7 is BELOW-NORMAL CPU and LOW I/O: right for
        # a detector that must not slow the user's desktop, wrong for one whose time limit was
        # measured from an interactive (normal-priority) run -- one daily sweep ran 535 s by hand and
        # past its 900 s limit as a task on 2026-12-03. 4-6 is normal. -Check compares it.
        [ValidateRange(0, 10)][int]$Priority = 7,
        [Parameter(Mandatory)][string]$Unwatched,
        [Parameter(Mandatory)][string]$Description,
        [string]$StatusFile,
        [scriptblock]$Preflight,
        [switch]$TestRun,
        [switch]$Check,
        [switch]$Remove
    )
    $taskName = $TaskName
    $runArg = ''
    if ($PythonScript) {
        if ($Payload) { Write-Error 'pass -Payload or -PythonScript, not both'; exit 2 }
        if (-not $PythonUnchecked) { Write-Error '-PythonScript needs -PythonUnchecked (what goes unchecked when it cannot run)'; exit 2 }
        if ($taskName -notmatch '^[A-Za-z0-9._-]+$') { Write-Error "task name '$taskName' cannot name a run (letters, digits, . _ -)"; exit 2 }
        # run-python-task.ps1 would bind a single-dash word to its own parameter (-S is -Script)
        $bad = @($PythonArgs | Where-Object { "$_" -match '^-[^-]' })
        if ($bad.Count) { Write-Error "-PythonArgs '$($bad -join ' ')': a script argument is a --long option or a value (run-python-task.ps1 header)"; exit 2 }
        if (-not $KitPinFile) { $KitPinFile = [string](Get-Variable -Name McpKitPinFile -ValueOnly -ErrorAction SilentlyContinue) }
        $Payload = Join-Path $PSScriptRoot 'run-python-task.ps1'
        $PayloadArgs = @('-Script', $PythonScript, '-Unchecked', $PythonUnchecked) +
            @(if ($PythonProject) { '-Project', $PythonProject }) +
            @(if ($KitPinFile) { '-PinFile', $KitPinFile }) + @($PythonArgs)
        $Requires = @($Requires) + @($PythonScript) + @(if ($KitPinFile) { $KitPinFile })
        $runArg = "/run:$taskName"
    } elseif (-not $Payload) {
        Write-Error 'pass -Payload (a script to run) or -PythonScript (a python detector)'
        exit 2
    }
    # $PSScriptRoot inside a dot-sourced file's function is THAT file's directory (the kit
    # checkout), never the consumer registrar's: the runner is this file's sibling.
    $runner   = Join-Path $PSScriptRoot 'run-hidden.vbs'

    foreach ($p in @(@($runner, $Payload) + $Requires)) {
        if (-not (Test-Path $p)) {
            # Refusing to register a task whose parts are missing: it would run, fail, and write
            # nothing, which reads exactly like a clean result.
            Write-Error "missing $p -- refusing to register a task that cannot run"
            exit 2
        }
    }

    # An argument with a space is quoted, so wscript hands it to run-hidden.vbs as ONE argument.
    # wscript has NO escape for a double quote inside one, and reads any argument starting with
    # '/' as a NAMED argument the payload never sees -- both are refused, never mangled.
    $unpassable = @($PayloadArgs | Where-Object { "$_" -match '"' -or "$_" -match '^/' })
    if ($unpassable.Count) { Write-Error "payload argument(s) wscript cannot pass through: $($unpassable -join ' ') (a double quote, or a leading /)"; exit 2 }
    $quotedArgs = @($PayloadArgs | ForEach-Object { if ("$_" -match '\s') { '"' + "$_" + '"' } else { "$_" } })
    $expectedArgs = "//B //Nologo `"$runner`"" + $(if ($runArg) { " $runArg" } else { '' }) + " `"$Payload`""
    if ($quotedArgs.Count) { $expectedArgs += ' ' + ($quotedArgs -join ' ') }

    if ($Remove) {
        try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false; Write-Output "removed $taskName" }
        catch { Write-Output "$taskName was not registered" }
        exit 0
    }

    # A REGISTRAR RUN FROM A WORKTREE BAKES AN EPHEMERAL PATH INTO A LIVE TASK.
    #
    # Every path written into the task -- the runner (this kit checkout), the payload and each
    # -Requires (usually the consumer's checkout) -- is wherever the caller's files live, so
    # running a registrar out of a session worktree, or loading this file from a kit worktree,
    # registers a task pointing at a directory that is deleted when the session ends. EVERY
    # baked path is asked, not this file's own directory: since the runner moved into a kit the
    # payload and the runner can sit in different checkouts, and either one can be the worktree. The task then fails silently at its next slot and reads on any status
    # report as a DARK check rather than a broken registration. Done to a live daily audit on 2026-09-20.
    #
    # ASK GIT, DO NOT MATCH A PATH. `-like '*\.claude\worktrees\*'` is a naming convention, not
    # the question: `git worktree add C:\tmp\wt` makes a real worktree the pattern misses.
    # `--git-dir` and `--git-common-dir` are equal in a primary checkout and differ in every
    # linked worktree, however it was spelled and wherever it lives.
    #
    # AFTER -Remove, BEFORE -Check, AND BOTH HALVES WERE LEARNED THE HARD WAY. Placed above
    # everything it refused -Remove, which is the remedy for a task a worktree already poisoned.
    # Placed below -Check it let -Check run from a worktree, where $expectedArgs is built from
    # THESE paths and therefore compares worktree paths against the live task's
    # primary-checkout paths: a confident DRIFTED verdict about a correct task. No -Force:
    # registering a live task from a worktree is never correct, because the task outlives the
    # worktree by construction.
    #
    # --path-format=absolute IS THE WHOLE FIX, AND ITS ABSENCE MADE THIS GUARD REFUSE
    # EVERYTHING. From a subdirectory -- which every asked directory is -- bare `rev-parse`
    # answers --git-dir absolute and --git-common-dir relative (../.git), so the strings differ
    # in a perfectly healthy checkout. It shipped because the only thing ever tested was the
    # REFUSAL, from a worktree, where it refused for the wrong reason and looked right. Both
    # directions are proven now: equal in the primary checkout (allow), and in a linked worktree
    # --git-dir is .git/worktrees/<name> against a common dir of .git (refuse).
    #
    # INVOKE-NATIVE AND A COUNT TEST, because the BLIND branch below was DEAD CODE without them:
    # with git off PATH, or outside a repo, the bare call was TERMINATING under EAP 'Stop' and
    # the script died with exit 1 -- the FINDINGS code -- before "Is git on PATH?" printed. The
    # COUNT test covers git < 2.31, which does not know --path-format and ECHOES the argument to
    # stdout with exit 0, so both variables come back as TWO-element arrays and PowerShell's array
    # `-ne` filters instead of comparing. WRAPPED IN @(...), because `@($null).Count` is ONE and a
    # one-line .Out unrolls to a bare STRING whose [0] is its first character.
    foreach ($_dir in @(@($runner, $Payload) + $Requires | ForEach-Object { Split-Path -Parent $_ } | Sort-Object -Unique)) {
        $_gd = Invoke-Native { git -C $_dir rev-parse --path-format=absolute --git-dir }
        $_gc = Invoke-Native { git -C $_dir rev-parse --path-format=absolute --git-common-dir }
        $_gitDir    = @(if ($_gd.Rc -eq 0) { $_gd.Out })
        $_gitCommon = @(if ($_gc.Rc -eq 0) { $_gc.Out })
        if ($_gitDir.Count -ne 1 -or $_gitCommon.Count -ne 1 -or
            -not $_gitDir[0] -or -not $_gitCommon[0]) {
            # BLIND IS REFUSE. Unable to tell a worktree from a checkout is not permission to
            # assume the safe one; a wrong allow leaves a live task pointing at nothing.
            [Console]::Error.WriteLine("git could not say whether $_dir is a worktree")
            [Console]::Error.WriteLine("Refusing rather than guessing. Is git on PATH, and is every task path in a checkout?")
            exit 2
        }
        if ($_gitDir[0] -ne $_gitCommon[0]) {
            # [Console]::Error, NOT Write-Error. `powershell.exe -File` returns 1 whenever the
            # script emitted an ErrorRecord no matter what `exit` says, and 1 is the FINDINGS code.
            [Console]::Error.WriteLine("refusing to register a task path in a worktree: $_dir")
            [Console]::Error.WriteLine("git-dir $($_gitDir[0]) differs from git-common-dir $($_gitCommon[0]).")
            [Console]::Error.WriteLine("That directory disappears with this session, so the task would read as a dark detector, not a broken path.")
            [Console]::Error.WriteLine("Run it from the primary checkouts instead, once merged.")
            exit 2
        }
    }

    $existing = $null
    try { $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction Stop } catch { }

    $_kind = if ($DaysOfWeek) { 'weekly' } else { 'daily' }

    if ($Check) {
        if (-not $existing) {
            Write-Output "CHECK: $taskName NOT registered -- $Unwatched"
            exit 1
        }
        $a = $existing.Actions[0]
        if ($a.Execute -ne 'wscript.exe' -or $a.Arguments -ne $expectedArgs) {
            Write-Output "CHECK: $taskName is registered but DRIFTED"
            Write-Output "  expected: wscript.exe $expectedArgs"
            Write-Output "  actual:   $($a.Execute) $($a.Arguments)"
            exit 1
        }
        # THE LIMIT AND THE PRIORITY ARE PART OF THE TASK (Get-TaskSettingsDrift, above).
        $drift = Get-TaskSettingsDrift $existing.Settings $TimeLimitMinutes $Priority
        if ($drift) {
            Write-Output "CHECK: $taskName is registered but its SETTINGS DRIFTED -- $drift"
            exit 1
        }
        # A DISABLED TASK IS NOT AN ARMED ONE. Reporting "registered" for a task that can never
        # fire is a guard that exists where it cannot fire.
        if ($existing.State -eq 'Disabled') {
            Write-Output "CHECK: $taskName is registered but DISABLED -- it can never fire"
            exit 1
        }
        if ($Repetition) {
            Assert-TaskRepetition $existing $taskName $Repetition
            # A REPEATING START STILL AHEAD IS A HOLE (Get-TaskRepeatStartDrift, above): the task
            # reads Ready and fires nothing until then.
            $_rep = @($existing.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskTimeTrigger' })
            foreach ($_r in $_rep) {
                $_late = Get-TaskRepeatStartDrift $_r (Get-Date)
                if ($_late) {
                    Write-Output "CHECK: $taskName is registered but its START has DRIFTED -- $_late"
                    Write-Output "  re-run this registrar: it anchors the interval at the last -At already past"
                    exit 1
                }
            }
            # A REPEATING TASK REGISTERED WITH A LOGON RUN: that trigger is half its schedule, so
            # -Check reads it the way it reads a daily task's catch-up (count, delay, can fire).
            if ($LogonDelay) {
                Assert-TaskCatchUp $existing $taskName $LogonDelay 'repeating'
            }
            $_also = if ($LogonDelay) { " + at logon after $LogonDelay" } else { '' }
            Write-Output "CHECK: $taskName registered and current (state $($existing.State), every $Repetition$_also)"
        } else {
            Assert-TaskCatchUp $existing $taskName $LogonDelay $_kind $At
            Write-Output "CHECK: $taskName registered and current (state $($existing.State))"
        }
        exit 0
    }

    # PROVE IT RUNS BEFORE SCHEDULING IT. A detector that cannot complete its own run would
    # write a status file a report then reads forever. Exit 2 is "could not look"
    # and disqualifies it; 0 (clean) and 1 (findings) are both a working run.
    if ($Preflight) { & $Preflight }
    if ($TestRun) {
        & powershell -NoProfile -ExecutionPolicy Bypass -File $Payload @PayloadArgs
        if ($LASTEXITCODE -gt 1) {
            Write-Error "$(Split-Path -Leaf $Payload) exited $LASTEXITCODE (not 0 or 1) -- refusing to schedule it"
            exit 2
        }
    }

    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument $expectedArgs
    $_logon = $null
    if ($LogonDelay) {
        # TWO TRIGGERS, AND THE SECOND ONE IS WHY THIS TASK IS EVER SEEN AGAIN.
        #
        # Measured 2026-09-20: four daily audits had
        # all last RUN on 09-18, while four others (08:30, 09:10, 10:30 and 16:15) had run since. Identical config, identical settings. The
        # discriminator was the CLOCK: every dark task fires at 07:40-08:15 and every healthy
        # one at 08:30 or later -- before and after the user logs on. `-LogonType
        # Interactive` cannot run unless the user is logged on AT THAT MINUTE, and
        # `-StartWhenAvailable` does not rescue it: missed-run catch-up applies to an
        # unavailable MACHINE, not to an unmet LOGON condition. One audit was dark for
        # 53h while holding a finding that a package updater had been wedged since 09-15. A
        # WEEKLY task is not exempt: a weekly miss costs seven days.
        #
        # S4U WAS THE OBVIOUS FIX AND IT IS THE WRONG ONE HERE, which is why this is a trigger
        # and not a principal. An S4U logon carries no credentials, and the re-measured evidence
        # holds: `gh auth status` reports its token source as (keyring); %AppData%\GitHub
        # CLI\hosts.yml carries NO oauth_token; credential.https://github.com.helper = `gh auth
        # git-credential`, so HTTPS git rides that same keyring token; both ssh keys refuse an
        # empty passphrase. Under S4U these audits would RUN AND FAIL AUTH, strictly worse than
        # not running: a detector that fails can still leave a status file that reads fresh.
        # (An audit that calls only a cloud CLI whose own credentials would survive S4U is kept on
        # the same mechanism as its siblings rather than split off for one exception.)
        #
        # So the principal stays Interactive and a LOGON trigger carries the catch-up, its delay
        # staggered per task so the audits do not all start at once. The residual gap is known:
        # a workstation that is off all day runs nothing; a staleness watcher on the status file says so.
        $_logon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
        $_logon.Delay = $LogonDelay
    }
    if ($Repetition) {
        $trigger = New-ScheduledTaskTrigger -Once -At $At `
            -RepetitionInterval ([System.Xml.XmlConvert]::ToTimeSpan($Repetition))
        $trigger.StartBoundary = ConvertTo-TaskLocalBoundary $At (Get-Date)
        $_when = "every $Repetition from $At"
        if ($_logon) {
            $trigger = @($trigger, $_logon)
            $_when += ", plus a run at logon after $LogonDelay"
        }
    } elseif ($DaysOfWeek) {
        $_slot = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $DaysOfWeek -At $At
        $_slot.StartBoundary = ConvertTo-TaskLocalBoundary $At
        $trigger = @($_slot, $_logon)
        $_when = "$DaysOfWeek at $At, plus a logon catch-up after $LogonDelay"
    } else {
        $_slot = New-ScheduledTaskTrigger -Daily -At $At
        $_slot.StartBoundary = ConvertTo-TaskLocalBoundary $At
        $trigger = @($_slot, $_logon)
        $_when = "daily at $At, plus a logon catch-up after $LogonDelay"
    }
    # Interactive: S4U ("run whether user logged on or not") also hides the window but breaks
    # anything touching the credential manager in a non-interactive token -- see above.
    $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive
    # A limit that kills a healthy run writes no status at all, which reads as a clean result.
    $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes $TimeLimitMinutes) -Priority $Priority

    if ($existing) {
        Set-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings | Out-Null
        Write-Output "updated $taskName ($_when)"
    } else {
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Description $Description | Out-Null
        Write-Output "registered $taskName ($_when)"
    }
    Write-Output "  action: wscript.exe $expectedArgs"
    if ($StatusFile) {
        Write-Output "  status: $StatusFile"
    }
    exit 0
}
