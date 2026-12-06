# checkout-sync.ps1 -- fast-forward the primary checkouts a workstation's scheduled tasks run.
#
# WHY THIS EXISTS. Scheduled tasks and editor hooks run scripts straight out of a PRIMARY checkout
# (the registrar refuses a worktree path). Nothing moves that checkout on its own: left alone it
# sits commits behind origin, so merged fixes do not run and detectors report against stale copies
# of themselves. A fix merged and not running is a guard that exists where it cannot fire, and a
# person remembering `git pull --ff-only` is not a mechanism.
#
# WHAT IT DOES, per row of the -ListFile (JSON array of {repo, branch?, venv?, pin?}):
#   - a branch row: Sync-Checkout (_checkout_sync.ps1) fetches origin and fast-forwards ONLY a
#     checkout on its branch, with no tracked changes and nothing origin lacks. Never a stash, a
#     reset or a branch switch. Anything else is REFUSED, left as found, and becomes a finding.
#   - a pin row (`"pin": "<file under -ReposRoot>"` holding `<tag> <sha>`): Sync-PinnedCheckout
#     detaches the checkout at that sha, so a source-pinned kit runs exactly what its consumer pins.
# Findings land in -StatusFile (one JSON posture object a dashboard or brief reads) and in the
# append-only -LogFile, written at decision time for every sync AND every refusal, so "when did
# this fix start running here" has an answer after the fact.
#
# WHAT IT DOES NOT DO. A build from source is a separate, deliberate path: moving the source moves
# no built binary. A merged change to a REGISTRAR changes no task until that registrar is re-run.
#
# Findings (kind):  wrong-branch  not on the listed branch: the tasks run unmerged code
#                   diverged      behind AND carrying local commits origin lacks
#                   dirty         behind, with tracked changes
#                   ff-failed     preconditions held and git still refused (reason = git's line)
#                   unqueried     could not look at that checkout (fetch failed, not a checkout,
#                                 malformed pin), or the -PluginCheck checker exited 2
#                   venv-failed   `uv sync --locked` of a row's `venv` project failed or timed out:
#                                 the scripts run a venv that is not that checkout's lock
#                   venv-launcher-only  the synced venv cannot be run in ONE process (_pyshim.ps1
#                                 header): the shims fall back to its launcher, two per run
#                   <checker kinds>  whatever -PluginCheck names (Get-PluginFindings: the contract)
#
# CODE THAT RUNS HERE AND IS NOT A CHECKOUT. Some code a workstation runs is synced by an app, not
# by git (editor plugins, for one). -PluginCheck names ONE checker of that copy; its findings ride
# this status file, so the same line answers "is the code that runs here the code that merged".
#
# THE INTERPRETER THE TASKS RUN IS CODE TOO. A row's `venv` names a uv project in that checkout;
# after the fast-forward this run syncs it -- `uv sync --locked`, bounded -- so <project>/.venv is
# exactly its uv.lock, and _pyshim.ps1 hands every script that interpreter. --locked: a lock that
# disagrees with its pyproject is REFUSED (a finding), never re-resolved here. A sync that changed
# a package is an audit row in the log, like a fast-forward.
# Exit: 0 clean / 1 findings / 2 could not look (any unqueried row, or the list itself).
[CmdletBinding()]
param(
    [switch]$Quiet,
    [switch]$SelfTest,
    # The consumer's list (REQUIRED for a run; a -SelfTest given one also validates it).
    [string]$ListFile = '',
    [string]$ReposRoot = "$env:USERPROFILE\source\repos",
    [string]$StatusFile = "$env:USERPROFILE\.claude\checkout-sync-status.json",
    [string]$LogFile = "$env:USERPROFILE\.claude\checkout-sync-log.jsonl",
    # Optional: a python checker of code that runs here and is NOT a checkout (`<checker> --json`,
    # contract at Get-PluginFindings). Empty = no such check. A fixture run passes a stand-in.
    [string]$PluginCheck = '',
    # Empty = uv.exe on PATH. A fixture run passes a stand-in.
    [string]$Uv = ''
)
$ErrorActionPreference = 'Stop'
if (-not $ListFile -and -not $SelfTest) { [Console]::Error.WriteLine('checkout-sync: -ListFile is required - nothing was checked'); exit 2 }
# pyshim-exempt: this script BUILDS a row's locked venv, so it cannot need one; its one python
# step (the -PluginCheck checker, if any) runs on PATH python.
if (-not $Uv) { $Uv = [string](Get-Command uv.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source) }
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
try { . (Join-Path $PSScriptRoot '_checkout_sync.ps1'); $null = Get-Command Sync-Checkout -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _checkout_sync.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
try { . (Join-Path $PSScriptRoot '_status.ps1'); $null = Get-Command Write-PostureStatus -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _status.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
# for Test-LockedPythonBypass only (the venv's one-process probe); nothing here runs the venv
try { . (Join-Path $PSScriptRoot '_pyshim.ps1'); $null = Get-Command Test-LockedPythonBypass -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _pyshim.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }

# One Sync-Checkout result -> a posture finding, or $null when the checkout is where it should be.
function Get-SyncFinding($R, [string]$Name, [string]$Branch) {
    if ($R.state -in @('current', 'synced')) { return $null }
    if ($R.state -eq 'blind') {
        return @{ kind = 'unqueried'; subject = $Name; detail = "could not look - $($R.reason)" }
    }
    $lag = if ($R.behind -gt 0) {
        $age = ''
        try { $age = ", oldest unapplied merge $([int]((Get-Date) - [DateTimeOffset]::Parse($R.oldest_unapplied).LocalDateTime).TotalHours)h old" } catch { }
        "$($R.behind) behind origin/$Branch$age"
    } else { "level with origin/$Branch" }
    $what = if ($R.state -eq 'ff-failed') { 'sync FAILED' } elseif ($R.behind -gt 0) { 'sync REFUSED' } else { 'NOT merged code' }
    return @{ kind = [string]$R.state; subject = $Name; detail = "$what ($($R.reason)) - $lag - scheduled tasks here run code that is not origin/$Branch" }
}

# The account-synced plugins, as posture findings. `<checker> --json` prints ONE object whose
# `state` is clean / findings / could_not_run and exits 0 / 1 / 2 to match. Anything that is not
# exactly that (python missing, no JSON, JSON that is not that object, a state, an exit code and a
# finding list that disagree, a row with no kind) is `unqueried`: a checker that did not answer
# has not said the plugins are current. `{}` with exit 0 is not an answer (reviewer, 2026-11-25).
function Get-PluginFindings([string]$Checker) {
    # Rows leave on the pipeline ONE BY ONE and the caller wraps them in @(): `return ,$rows` handed
    # back an array holding an EMPTY array for a clean answer -- one finding that named nothing, and
    # "clean ... 1 finding(s)" in the status file (caught by a live run, 2026-11-25).
    $blind = { param([string]$Why) @{ kind = 'unqueried'; subject = 'plugins'; detail = "could not look - $Why" } }
    if (-not (Test-Path -LiteralPath $Checker)) { return (& $blind "no checker at $Checker") }
    $res = Invoke-Native { python $Checker --json }
    if ($null -eq $res.Rc) { return (& $blind 'python could not be started') }
    $doc = $null
    try { $doc = (@($res.Out) -join "`n") | ConvertFrom-Json } catch { }
    if ($null -eq $doc -or $res.Rc -notin @(0, 1, 2)) { return (& $blind "the checker exited $($res.Rc) and printed no JSON") }
    $want = @('clean', 'findings', 'could_not_run')[[int]$res.Rc]
    $state = if ($doc -is [pscustomobject] -and $doc.PSObject.Properties['state']) { [string]$doc.state } else { '' }
    if ($state -cne $want) { return (& $blind "the checker exited $($res.Rc) and its JSON says state '$state', not '$want'") }
    $rows = @($doc.findings | Where-Object { $_ } | ForEach-Object { @{ kind = [string]$_.kind; subject = [string]$_.subject; detail = [string]$_.detail } })
    if (@($rows | Where-Object { -not $_.kind }).Count) { return (& $blind "the checker named a finding with no kind") }
    if ($res.Rc -eq 2) { $rows += @{ kind = 'unqueried'; subject = 'plugins'; detail = "could not look - $($doc.error)" } }
    elseif (($res.Rc -eq 1) -ne ($rows.Count -gt 0)) { return (& $blind "the checker exited $($res.Rc) with $($rows.Count) finding(s)") }
    return $rows
}

# One row's locked venv -> @{ finding = <finding or $null>; changes = <uv's +/-/~ lines> }.
# BOUNDED: a sync that must fetch (a moved lock, a git source) can hang on the network, and a
# hung child outlives the task's limit (Invoke-NativeBounded's header). Timed out = venv-failed.
$VENV_SYNC_S = 300
function Sync-ScriptsVenv([string]$Repo, [string]$Project, [string]$UvExe) {
    $subject = "$(Split-Path -Leaf $Repo)/$Project/.venv"
    $blind = { param([string]$Why) @{ finding = @{ kind = 'unqueried'; subject = $subject; detail = "could not look - $Why" }; changes = @() } }
    $dir = Join-Path $Repo $Project
    if (-not (Test-Path -LiteralPath (Join-Path $dir 'uv.lock'))) { return (& $blind "no $Project\uv.lock in $Repo") }
    if (-not $UvExe -or -not (Test-Path -LiteralPath $UvExe)) { return (& $blind 'no uv on PATH') }
    $r = Invoke-NativeBounded -FilePath $UvExe -ArgumentList @('sync', '--locked', '--project', $dir) -TimeoutSeconds $VENV_SYNC_S
    $changes = @($r.All | Where-Object { $_ -match '^\s*[-+~] \S' } | ForEach-Object { $_.Trim() })
    if ($r.TimedOut) { return @{ finding = @{ kind = 'venv-failed'; subject = $subject; detail = "uv sync --locked did not finish in ${VENV_SYNC_S}s (killed) - the detectors run the venv as it was" }; changes = $changes } }
    if ($null -eq $r.Rc) { return (& $blind "uv could not be started: $(@($r.Err)[-1])") }
    if ($r.Rc -ne 0) {
        $why = @($r.All | Where-Object { $_.Trim() }) | Select-Object -Last 1
        return @{ finding = @{ kind = 'venv-failed'; subject = $subject; detail = "uv sync --locked exited $($r.Rc) ($why) - the detectors run a venv that is not $Project\uv.lock" }; changes = $changes }
    }
    # THE ONE-PROCESS WATCHER (_pyshim.ps1 header): the shims run the venv's base interpreter
    # directly; this proves that still IS the venv after every sync, or makes them fall back.
    $vpy = Join-Path $dir '.venv\Scripts\python.exe'
    if (Test-Path -LiteralPath $vpy) {
        # contained: a probe that cannot start or a marker that cannot be written is THIS row's
        # finding, never a crash that drops every other checkout's (reviewer 1057)
        try { $why = Test-LockedPythonBypass $vpy } catch { $why = "the one-process probe could not run: $($_.Exception.Message)" }
        if ($why) { return @{ finding = @{ kind = 'venv-launcher-only'; subject = $subject; detail = $why }; changes = $changes } }
    }
    return @{ finding = $null; changes = $changes }
}

# The whole run, as a function so the selftest drives exactly what the task runs. Returns the exit code.
function Invoke-CheckoutSync([string]$List, [string]$Root, [string]$Status, [string]$Log, [string]$Plugins, [string]$UvExe, [switch]$Silent) {
    try {
        $rows = @((Get-Content -Raw -LiteralPath $List | ConvertFrom-Json).checkouts)
        # An empty list agrees perfectly with "everything is current": it must not exit 0.
        if (-not $rows -or -not ($rows | Where-Object { $_ })) { throw "no checkouts listed in $List" }
        $findings = @(); $results = @()
        foreach ($row in $rows) {
            if (-not $row.repo) { throw "a row in $List has no repo" }
            $branch = if ($row.branch) { [string]$row.branch } else { 'main' }
            # A `pin` row is a catalog checkout held DETACHED at the sha a pin file names (`pin` is a
            # path under the repos root, read AFTER the rows above it ran: list the consumer's own
            # checkout first, so a pin it just fast-forwarded to is the one applied).
            if ($row.pin) {
                $r = Sync-PinnedCheckout -Repo (Join-Path $Root $row.repo) -PinFile (Join-Path $Root $row.pin)
                $f = if ($r.state -in @('current', 'synced')) { $null }
                     elseif ($r.state -eq 'blind') { @{ kind = 'unqueried'; subject = [string]$row.repo; detail = "could not look - $($r.reason)" } }
                     else { @{ kind = [string]$r.state; subject = [string]$row.repo; detail = "NOT at its pin ($($r.reason)) - $($r.branch) from $($row.pin) - code that runs from here is not what the pin names" } }
            } else {
                $r = Sync-Checkout -Repo (Join-Path $Root $row.repo) -Branch $branch
                $f = Get-SyncFinding $r ([string]$row.repo) $branch
            }
            $results += $r
            if ($f) { $findings += $f }
            # THE ACTION'S AUDIT ROW, at decision time: a move and a refusal are both decisions.
            if ($r.state -ne 'current') {
                $line = [ordered]@{ at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); checkout = [string]$row.repo }
                foreach ($k in 'state', 'reason', 'branch', 'before', 'after', 'behind', 'ahead', 'dirty', 'oldest_unapplied') { $line[$k] = $r.$k }
                New-Item -ItemType Directory -Force -Path (Split-Path $Log) | Out-Null
                [IO.File]::AppendAllText($Log, ($line | ConvertTo-Json -Compress) + "`n", (New-Object Text.UTF8Encoding $false))
            }
            # the row's locked venv, synced to what the checkout now holds (a refused fast-forward
            # still runs ITS lock: the venv must match the code the tasks actually run)
            if ($row.venv -and $r.state -ne 'blind') {
                $v = Sync-ScriptsVenv -Repo (Join-Path $Root $row.repo) -Project ([string]$row.venv) -UvExe $UvExe
                if ($v.finding) { $findings += $v.finding }
                if ($v.finding -or $v.changes) {
                    $line = [ordered]@{ at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); checkout = [string]$row.repo
                                        venv = [string]$row.venv; state = $(if ($v.finding) { [string]$v.finding.kind } else { 'venv-synced' })
                                        reason = $(if ($v.finding) { [string]$v.finding.detail } else { '' }); changes = @($v.changes) }
                    New-Item -ItemType Directory -Force -Path (Split-Path $Log) | Out-Null
                    [IO.File]::AppendAllText($Log, ($line | ConvertTo-Json -Compress) + "`n", (New-Object Text.UTF8Encoding $false))
                }
            }
        }
        # -Plugins is the checker's path; the task's line at the bottom always passes it.
        if ($Plugins) { $findings += @(Get-PluginFindings $Plugins) }
        $blind = @($findings | Where-Object { $_.kind -eq 'unqueried' })
        $state = if ($findings) { 'findings' } else { 'clean' }
        Write-PostureStatus -Path $Status -Body @{ state = $state; count = $findings.Count; findings = $findings; checkouts = $results }
        # [Console]::Out, NOT Write-Output: this function's pipeline output IS its return value,
        # and a summary line in it made `exit (Invoke-CheckoutSync ...)` exit an ARRAY -- 0 --
        # on every hand run, blind or not (review). Only the exit code may leave on the pipeline.
        if (-not $Silent) {
            [Console]::Out.WriteLine("checkout-sync: $state ($($results.Count) checkout(s), $(@($results | Where-Object { $_.state -eq 'synced' }).Count) fast-forwarded, $($findings.Count) finding(s))")
            $results | Where-Object { $_.state -eq 'synced' } | ForEach-Object { [Console]::Out.WriteLine("  synced $($_.repo) $($_.before.Substring(0, 7))..$($_.after.Substring(0, 7))") }
            $findings | ForEach-Object { [Console]::Out.WriteLine("  $($_.kind) $($_.subject) - $($_.detail)") }
        }
        if ($blind) { return 2 }
        if ($findings) { return 1 }
        return 0
    } catch {
        $msg = $_.Exception.Message
        try { Write-PostureStatus -Path $Status -Body @{ state = 'could_not_run'; error = $msg; findings = @() } } catch { }
        [Console]::Error.WriteLine("checkout-sync: could not look - $msg")
        return 2
    }
}

if ($SelfTest) {
    $f = @()
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('checkout-sync-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $root = Join-Path $tmp 'repos'
    $origin = Join-Path $tmp 'origin.git'
    $seed = Join-Path $tmp 'seed'
    function G {
        $a = $args
        $res = Invoke-Native { git -c user.name=selftest -c user.email=selftest@invalid -c advice.detachedHead=false @a }
        if ($res.Rc -ne 0) { throw "selftest fixture: git $($a -join ' ') failed: $($res.All -join ' | ')" }
        ((@($res.Out) -join "`n").Trim())
    }
    function Clone([string]$Name) { $d = Join-Path $root $Name; $null = G clone --quiet $origin $d; $d }
    function Put([string]$Dir, [string]$File, [string]$Text) { [IO.File]::WriteAllText((Join-Path $Dir $File), $Text) }
    function Want([string]$Label, $Got, $Expect) { if ([string]$Got -ne [string]$Expect) { $script:f += "$Label -> '$Got' (expected '$Expect')" } }
    try {
        New-Item -ItemType Directory -Force -Path $root | Out-Null
        $null = G init --quiet --bare -b main $origin
        $null = G clone --quiet $origin $seed
        $null = G -C $seed symbolic-ref HEAD refs/heads/main
        Put $seed 'a.txt' "one`n"
        $null = G -C $seed add a.txt
        $null = G -C $seed commit --quiet -m c1
        $null = G -C $seed push --quiet origin main

        # Fixtures cloned at c1, then each given the state it tests, then origin moves to c2.
        $clean = Clone 'clean'
        $dirty = Clone 'dirty';       Put $dirty 'a.txt' "local edit`n"
        $branch = Clone 'branch';     $null = G -C $branch checkout --quiet -b feature
        $div = Clone 'diverged';      Put $div 'b.txt' "local`n"; $null = G -C $div add b.txt; $null = G -C $div commit --quiet -m local
        $untr = Clone 'untracked';    Put $untr 'scratch.log' "mine`n"
        $look = Clone 'nomerge'
        $coll = Clone 'collide';      Put $coll 'new.txt' "untracked, in the way`n"
        $deadRemote = Clone 'deadremote'; $null = G -C $deadRemote remote set-url origin (Join-Path $tmp 'no-such-origin.git')
        # a uv.lock, so the venv step WOULD run there: only the blind-state guard keeps uv off it
        New-Item -ItemType Directory -Force -Path (Join-Path $deadRemote 'scripts') | Out-Null
        Put (Join-Path $deadRemote 'scripts') 'uv.lock' "version = 1`n"
        Put $seed 'a.txt' "two`n"; Put $seed 'new.txt' "upstream`n"
        $null = G -C $seed add a.txt new.txt
        $null = G -C $seed commit --quiet -m c2
        $null = G -C $seed push --quiet origin main
        $c2 = G -C $seed rev-parse HEAD
        $current = Clone 'current'
        $levelDirty = Clone 'leveldirty'; Put $levelDirty 'a.txt' "edited after the sync`n"
        $levelAhead = Clone 'levelahead'; Put $levelAhead 'c.txt' "unpushed`n"; $null = G -C $levelAhead add c.txt; $null = G -C $levelAhead commit --quiet -m unpushed
        $branchLevel = Clone 'branchlevel'; $null = G -C $branchLevel checkout --quiet -b side

        # DIRECTION 1: a clean main that is behind gets synced, and only that.
        $r = Sync-Checkout -Repo $clean
        Want 'clean main behind -> state' $r.state 'synced'
        Want 'clean main behind -> HEAD is origin' (G -C $clean rev-parse HEAD) $c2
        Want 'clean main behind -> behind after' $r.behind 0
        Want 'clean main behind -> before/after recorded' ($r.before -ne $r.after) $true
        $r = Sync-Checkout -Repo $current
        Want 'level main -> state' $r.state 'current'
        $r = Sync-Checkout -Repo $untr
        Want 'untracked file does not block -> state' $r.state 'synced'
        Want 'untracked file survives' (Test-Path (Join-Path $untr 'scratch.log')) $true

        # -NoMerge reads and moves nothing.
        $r = Sync-Checkout -Repo $look -NoMerge
        Want 'NoMerge on a syncable checkout -> state' $r.state 'behind'
        Want 'NoMerge -> HEAD unmoved' ((G -C $look rev-parse HEAD) -ne $c2) $true

        # DIRECTION 2: every other shape is refused, left EXACTLY as found, and says why.
        $c1 = G -C $dirty rev-parse HEAD
        $r = Sync-Checkout -Repo $dirty
        Want 'dirty -> state' $r.state 'dirty'
        Want 'dirty -> reason' ($r.reason -match '1 tracked change') $true
        Want 'dirty -> HEAD unmoved' (G -C $dirty rev-parse HEAD) $c1
        Want 'dirty -> edit kept' ([IO.File]::ReadAllText((Join-Path $dirty 'a.txt'))) "local edit`n"
        Want 'dirty -> nothing stashed' (G -C $dirty stash list) ''
        $r = Sync-Checkout -Repo $branch
        Want 'wrong branch -> state' $r.state 'wrong-branch'
        Want 'wrong branch -> reason' ($r.reason -match "on 'feature'") $true
        Want 'wrong branch -> branch unswitched' (G -C $branch branch --show-current) 'feature'
        Want 'wrong branch -> HEAD unmoved' (G -C $branch rev-parse HEAD) $c1
        $r = Sync-Checkout -Repo $branchLevel
        Want 'wrong branch level with origin is still a finding' $r.state 'wrong-branch'
        # LEVEL with origin but not merged code: nothing to refuse, still a finding.
        $r = Sync-Checkout -Repo $levelDirty
        Want 'level + tracked edit -> state' $r.state 'dirty'
        $r = Sync-Checkout -Repo $levelAhead
        Want 'level + unpushed commit -> state' $r.state 'diverged'
        Want 'level + unpushed commit -> counts' "$($r.ahead)/$($r.behind)" '1/0'
        $dh = G -C $div rev-parse HEAD
        $r = Sync-Checkout -Repo $div
        Want 'diverged -> state' $r.state 'diverged'
        Want 'diverged -> counts' "$($r.ahead)/$($r.behind)" '1/1'
        Want 'diverged -> HEAD unmoved' (G -C $div rev-parse HEAD) $dh
        $r = Sync-Checkout -Repo $coll
        Want 'untracked file in the way -> state' $r.state 'ff-failed'
        Want 'untracked file in the way -> HEAD unmoved' (G -C $coll rev-parse HEAD) $c1
        Want 'untracked file in the way -> file kept' ([IO.File]::ReadAllText((Join-Path $coll 'new.txt'))) "untracked, in the way`n"
        # COULD NOT LOOK is neither current nor behind: the counts stay -1.
        $r = Sync-Checkout -Repo $deadRemote
        Want 'dead remote -> state' $r.state 'blind'
        Want 'dead remote -> behind unknown' $r.behind -1
        $r = Sync-Checkout -Repo (Join-Path $tmp 'not-a-repo')
        Want 'not a checkout -> state' $r.state 'blind'

        # THE WHOLE RUN, as the task runs it: exit codes, status file, audit log.
        $st = Join-Path $tmp 'status.json'; $lg = Join-Path $tmp 'log.jsonl'; $ls = Join-Path $tmp 'list.json'
        $run = {
            param([string]$Json)
            [IO.File]::WriteAllText($ls, $Json)
            $script:rc = Invoke-CheckoutSync -List $ls -Root $root -Status $st -Log $lg -Silent
            Get-Content -Raw $st | ConvertFrom-Json
        }
        # A PINNED ROW: a catalog checkout held DETACHED at the sha its consumer's pin file names.
        # Both directions: moved when clean (forward and BACK -- a pin can go down), refused when dirty.
        $pinned = Clone 'pinned'; $null = G -C $pinned checkout --quiet --detach $c1
        $pinDirty = Clone 'pindirty'; $null = G -C $pinDirty checkout --quiet --detach $c1; Put $pinDirty 'a.txt' "mine`n"
        $pinFile = Join-Path $root 'kit.ref'
        [IO.File]::WriteAllText($pinFile, "v9.9.9 $c2`n")
        $r = Sync-PinnedCheckout -Repo $pinned -PinFile $pinFile
        Want 'pinned behind -> synced to the pin' "$($r.state) $(G -C $pinned rev-parse HEAD)" "synced $c2"
        Want 'pinned -> stays detached' (G -C $pinned branch --show-current) ''
        $r = Sync-PinnedCheckout -Repo $pinned -PinFile $pinFile
        Want 'pinned at the pin -> current' $r.state 'current'
        [IO.File]::WriteAllText($pinFile, "v9.9.8 $c1`n")
        $r = Sync-PinnedCheckout -Repo $pinned -PinFile $pinFile
        Want 'pin moved DOWN -> synced back' "$($r.state) $(G -C $pinned rev-parse HEAD)" "synced $c1"
        $r = Sync-PinnedCheckout -Repo $pinDirty -PinFile $pinFile
        Want 'pinned + tracked edit at the pin -> dirty, edit kept' "$($r.state) $([IO.File]::ReadAllText((Join-Path $pinDirty 'a.txt')))" "dirty mine`n"
        [IO.File]::WriteAllText($pinFile, "v9.9.9 $c2`n")
        $r = Sync-PinnedCheckout -Repo $pinDirty -PinFile $pinFile
        Want 'pinned + tracked edit off the pin -> dirty, HEAD unmoved' "$($r.state) $(G -C $pinDirty rev-parse HEAD)" "dirty $c1"
        [IO.File]::WriteAllText($pinFile, "v9.9.9 $('0' * 40)`n")
        $r = Sync-PinnedCheckout -Repo $pinned -PinFile $pinFile
        Want 'a pin origin does not have -> ff-failed, HEAD unmoved' "$($r.state) $(G -C $pinned rev-parse HEAD)" "ff-failed $c1"
        [IO.File]::WriteAllText($pinFile, "main`n")
        Want 'a malformed pin file -> blind' (Sync-PinnedCheckout -Repo $pinned -PinFile $pinFile).state 'blind'
        Want 'no pin file -> blind' (Sync-PinnedCheckout -Repo $pinned -PinFile (Join-Path $tmp 'none.ref')).state 'blind'
        [IO.File]::WriteAllText($pinFile, "v9.9.9 $c2`n")
        $s = & $run '{"checkouts":[{"repo":"current"},{"repo":"pinned","pin":"kit.ref"}]}'
        Want 'run: a pinned row moved -> exit 0, at the pin' "$($script:rc) $(G -C $pinned rev-parse HEAD)" "0 $c2"
        $s = & $run '{"checkouts":[{"repo":"pindirty","pin":"kit.ref"}]}'
        Want 'run: a pinned row refused -> exit 1, dirty finding' "$($script:rc) $(@($s.findings).kind -join ',')" '1 dirty'
        $s = & $run '{"checkouts":[{"repo":"pinned","pin":"no-such.ref"}]}'
        Want 'run: a pinned row blind -> exit 2, unqueried' "$($script:rc) $(@($s.findings).kind -join ',')" '2 unqueried'
        $s = & $run '{"checkouts":[{"repo":"current"},{"repo":"clean"}]}'
        Want 'run: all level -> exit' $script:rc 0
        Want 'run: all level -> state' $s.state 'clean'
        $s = & $run '{"checkouts":[{"repo":"current"},{"repo":"dirty","branch":"main"}]}'
        Want 'run: a refusal -> exit' $script:rc 1
        Want 'run: a refusal -> finding kind' (@($s.findings).kind -join ',') 'dirty'
        Want 'run: a refusal -> says REFUSED and how far behind' (@($s.findings)[0].detail -match 'REFUSED .*1 behind origin/main') $true
        $logged = @(Get-Content $lg | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.checkout -eq 'dirty' })
        Want 'run: the refusal is in the audit log' (@($logged).Count -ge 1 -and $logged[-1].state -eq 'dirty') $true
        $s = & $run '{"checkouts":[{"repo":"current"},{"repo":"deadremote"}]}'
        Want 'run: a blind checkout -> exit 2' $script:rc 2
        Want 'run: a blind checkout -> unqueried' (@($s.findings).kind -join ',') 'unqueried'
        $s = & $run '{"checkouts":[]}'
        Want 'run: an empty list -> exit 2' $script:rc 2
        Want 'run: an empty list -> could_not_run' $s.state 'could_not_run'
        $s = & $run 'not json'
        Want 'run: an unreadable list -> exit 2' $script:rc 2
        # THE -PluginCheck CHECKER, through stand-in checkers: each prints what the real one would.
        $pc = Join-Path $tmp 'pc.py'
        $plug = {
            param([string]$Py)
            [IO.File]::WriteAllText($pc, $Py)
            [IO.File]::WriteAllText($ls, '{"checkouts":[{"repo":"current"}]}')
            $script:rc = Invoke-CheckoutSync -List $ls -Root $root -Status $st -Log $lg -Plugins $pc -Silent
            Get-Content -Raw $st | ConvertFrom-Json
        }
        $s = & $plug "import json,sys`nprint(json.dumps({'state':'clean','findings':[],'notes':['ok']}))"
        Want 'plugins current -> exit 0' $script:rc 0
        Want 'plugins current -> clean' $s.state 'clean'
        Want 'plugins current -> NO finding row, not an empty one' "$($s.count):$(@($s.findings | Where-Object { $null -ne $_ }).Count):$(($s.findings | ConvertTo-Json -Compress -Depth 3))" '0:0:'
        $s = & $plug "import json,sys`nprint(json.dumps({'state':'findings','findings':[{'kind':'plugin-stale','subject':'plugin-a','detail':'1 commit(s) behind'}]}))`nsys.exit(1)"
        Want 'a stale plugin -> exit 1' $script:rc 1
        Want 'a stale plugin -> its row, as the checker named it' "$(@($s.findings)[0].kind) $(@($s.findings)[0].subject) $(@($s.findings)[0].detail)" 'plugin-stale plugin-a 1 commit(s) behind'
        $s = & $plug "import json,sys`nprint(json.dumps({'state':'could_not_run','findings':[],'error':'GitHub unreachable'}))`nsys.exit(2)"
        Want 'the checker could not look -> exit 2' $script:rc 2
        Want 'the checker could not look -> unqueried, with its reason' "$(@($s.findings)[0].kind) $(@($s.findings)[0].detail)" 'unqueried could not look - GitHub unreachable'
        $s = & $plug "import json,sys`nprint(json.dumps({'state':'could_not_run','findings':[{'kind':'plugin-double','subject':'plugin-a','detail':'d'}],'error':'e'}))`nsys.exit(2)"
        Want 'could not look WITH a layout finding -> both rows' (@($s.findings).kind -join ',') 'plugin-double,unqueried'
        $s = & $plug "raise SystemExit(3)"
        Want 'a checker that crashed -> exit 2' $script:rc 2
        Want 'a checker that crashed -> unqueried' (@($s.findings).kind -join ',') 'unqueried'
        $s = & $plug "print('not json')"
        Want 'a checker that printed no JSON -> exit 2, never clean' "$($script:rc) $($s.state)" '2 findings'
        $s = & $plug "import json,sys`nprint(json.dumps({'state':'clean','findings':[]}))`nsys.exit(1)"
        Want 'exit 1 with no finding named -> unqueried, not clean' (@($s.findings).kind -join ',') 'unqueried'
        $s = & $plug "import json`nprint(json.dumps({'state':'findings','findings':[{'kind':'plugin-stale','subject':'x','detail':'d'}]}))"
        Want 'exit 0 WITH a finding -> unqueried, the two disagree' (@($s.findings).kind -join ',') 'unqueried'
        foreach ($off in @('{}', '[]', '3', '"hello"', '{"findings":[],"notes":["ok"]}', '{"state":"could_not_run","findings":[],"error":"e"}', '{"state":"findings","findings":[]}')) {
            $s = & $plug "print('$off')"
            Want "exit 0 with JSON that is not the clean answer ($off) -> exit 2, unqueried" "$($script:rc) $(@($s.findings).kind -join ',')" '2 unqueried'
        }
        $s = & $plug "import sys`nprint('{`"state`":`"clean`",`"findings`":[]}')`nsys.exit(2)"
        Want 'exit 2 whose JSON says clean -> unqueried, never clean' "$($script:rc) $(@($s.findings).kind -join ',')" '2 unqueried'
        $s = & $plug "import sys`nprint('{`"state`":`"findings`",`"findings`":[`"a bare string`"]}')`nsys.exit(1)"
        Want 'a finding with no kind -> unqueried, never a row that names nothing' "$($script:rc) $(@($s.findings).kind -join ',')" '2 unqueried'
        [IO.File]::WriteAllText($ls, '{"checkouts":[{"repo":"current"}]}')
        $script:rc = Invoke-CheckoutSync -List $ls -Root $root -Status $st -Log $lg -Plugins (Join-Path $tmp 'gone.py') -Silent
        Want 'a checker that is not there -> exit 2' $script:rc 2
        # THE LOCKED VENV, through stand-in uv's (a .cmd: CreateProcess runs it as the real exe is run).
        $vrepo = Clone 'venvrepo'
        New-Item -ItemType Directory -Force -Path (Join-Path $vrepo 'scripts') | Out-Null
        Put (Join-Path $vrepo 'scripts') 'uv.lock' "version = 1`n"
        $uvArgs = Join-Path $tmp 'uv-args.txt'
        $uvStub = Join-Path $tmp 'uv.cmd'
        $venv = {
            param([string]$Body, [string]$Json = '{"checkouts":[{"repo":"venvrepo","venv":"scripts"}]}', [string]$UvPath = $uvStub)
            [IO.File]::WriteAllText($uvStub, "@echo off`r`necho %*> `"$uvArgs`"`r`n$Body`r`n")
            Remove-Item -LiteralPath $uvArgs -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText($ls, $Json)
            $script:rc = Invoke-CheckoutSync -List $ls -Root $root -Status $st -Log $lg -UvExe $UvPath -Silent
            Get-Content -Raw $st | ConvertFrom-Json
        }
        $logN = { @(Get-Content $lg | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.venv }).Count }
        $n0 = & $logN
        $s = & $venv "echo Resolved 3 packages 1>&2`r`necho Installed 1 package 1>&2`r`necho  + six==1.17.0 1>&2`r`necho  - six==1.16.0 1>&2`r`nexit /b 0"
        Want 'venv synced -> exit 0' $script:rc 0
        Want 'venv synced -> clean' $s.state 'clean'
        Want 'venv synced -> uv ran sync --locked on the row''s project' ((Get-Content -Raw $uvArgs).Trim()) "sync --locked --project $(Join-Path $vrepo 'scripts')"
        $last = Get-Content $lg | Select-Object -Last 1 | ConvertFrom-Json
        Want 'venv synced -> a log row naming the package moves' "$($last.state) $(@($last.changes) -join ',')" 'venv-synced + six==1.17.0,- six==1.16.0'
        $n1 = & $logN
        $s = & $venv "echo Audited 3 packages 1>&2`r`nexit /b 0"
        Want 'venv level -> exit 0' $script:rc 0
        Want 'venv level -> NO log row (nothing moved)' (& $logN) $n1
        Want 'venv synced added exactly one log row' ($n1 - $n0) 1
        $s = & $venv "echo error: The lockfile at ``uv.lock`` needs to be updated, but ``--locked`` was provided. 1>&2`r`nexit /b 2"
        Want 'lock disagrees with pyproject -> exit 1' $script:rc 1
        Want 'lock disagrees -> venv-failed with uv''s reason' "$(@($s.findings)[0].kind) $([bool](@($s.findings)[0].detail -match 'exited 2 .*needs to be updated'))" 'venv-failed True'
        Want 'lock disagrees -> in the audit log' (Get-Content $lg | Select-Object -Last 1 | ConvertFrom-Json).state 'venv-failed'
        $script:VENV_SYNC_S = 2
        $s = & $venv "ping -n 30 127.0.0.1 >nul`r`nexit /b 0"
        $script:VENV_SYNC_S = 300
        Want 'a hung sync -> exit 1, killed at the bound' "$($script:rc) $(@($s.findings)[0].kind) $([bool](@($s.findings)[0].detail -match 'did not finish in 2s'))" '1 venv-failed True'
        # THE ONE-PROCESS WATCHER IS WIRED: a synced venv whose pyvenv.cfg `home` holds no
        # python.exe cannot be run directly -> venv-launcher-only (pyshim-selftest.ps1 proves the
        # probe itself both ways, on a real venv).
        $fakeVenv = Join-Path $vrepo 'scripts\.venv'
        New-Item -ItemType Directory -Force -Path (Join-Path $fakeVenv 'Scripts') | Out-Null
        [IO.File]::WriteAllText((Join-Path $fakeVenv 'Scripts\python.exe'), '')
        [IO.File]::WriteAllText((Join-Path $fakeVenv 'pyvenv.cfg'), "home = $(Join-Path $tmp 'no-python-here')`r`n")
        $s = & $venv 'exit /b 0'
        Remove-Item -LiteralPath $fakeVenv -Recurse -Force
        Want 'a venv the shims cannot run directly -> exit 1, venv-launcher-only' "$($script:rc) $(@($s.findings)[0].kind) $([bool](@($s.findings)[0].detail -match 'no base interpreter'))" '1 venv-launcher-only True'
        $s = & $venv 'exit /b 0' -UvPath (Join-Path $tmp 'no-uv.exe')
        Want 'no uv -> exit 2, unqueried' "$($script:rc) $(@($s.findings).kind -join ',')" '2 unqueried'
        $s = & $venv 'exit /b 0' -Json '{"checkouts":[{"repo":"current","venv":"scripts"}]}'
        Want 'a venv row with no uv.lock -> exit 2, unqueried' "$($script:rc) $(@($s.findings).kind -join ',')" '2 unqueried'
        $s = & $venv 'exit /b 7' -Json '{"checkouts":[{"repo":"venvrepo"}]}'
        Want 'a row with no venv -> uv never runs' "$($script:rc) $(Test-Path -LiteralPath $uvArgs)" '0 False'
        $s = & $venv 'exit /b 0' -Json '{"checkouts":[{"repo":"deadremote","venv":"scripts"}]}'
        Want 'a blind checkout -> no venv sync on top (uv never runs)' "$($script:rc) $(Test-Path -LiteralPath $uvArgs)" '2 False'
        # NOT SILENT, as a hand run is: the return must still be ONE integer, not the summary lines.
        [IO.File]::WriteAllText($ls, '{"checkouts":[{"repo":"deadremote"}]}')
        $loud = @(Invoke-CheckoutSync -List $ls -Root $root -Status $st -Log $lg)
        Want 'run without -Silent -> one integer returned' "$($loud.Count):$($loud[0])" '1:2'
    } catch {
        $f += "selftest crashed: $($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    # THE TASK'S OWN LINE must hand the run the checker, and the checker must be there: a
    # -Plugins nobody passes is the plugin check wired to nothing.
    $me = Get-Content -Raw -LiteralPath $PSCommandPath
    if ($me -notmatch '(?m)^exit \(Invoke-CheckoutSync [^\r\n]*-Plugins \$PluginCheck') { $f += 'the run at the bottom of this script does not pass -Plugins $PluginCheck' }
    if ($me -notmatch '(?m)^exit \(Invoke-CheckoutSync [^\r\n]*-UvExe \$Uv\b') { $f += 'the run at the bottom of this script does not pass -UvExe $Uv: the venv sync is wired to nothing' }
    # A LIST GIVEN TO -SelfTest must parse and name at least one checkout, or the task syncs
    # nothing; a -PluginCheck given must exist, or the plugin check is wired to nothing.
    if ($ListFile) {
        try { if (-not @((Get-Content -Raw -LiteralPath $ListFile | ConvertFrom-Json).checkouts | Where-Object { $_.repo })) { $f += "$ListFile lists no checkout" } }
        catch { $f += "$ListFile unreadable: $($_.Exception.Message)" }
    }
    if ($PluginCheck -and -not (Test-Path -LiteralPath $PluginCheck)) { $f += "no plugin checker at $PluginCheck" }
    if ($f) { $f | ForEach-Object { Write-Output "  SELFTEST FAIL: $_" }; Write-Output 'checkout-sync: selftest FAILED'; exit 1 }
    Write-Output 'checkout-sync: selftest OK (clean main synced; a pinned checkout moved to its pin both ways, refused dirty; dirty, wrong-branch, diverged and blocked checkouts refused untouched with a reason; blind is exit 2; account-plugin findings carried, a checker that did not answer is unqueried; the locked venv synced, a refused/hung sync is venv-failed, no uv is unqueried; a venv the shims cannot run directly is venv-launcher-only)'
    exit 0
}

exit (Invoke-CheckoutSync -List $ListFile -Root $ReposRoot -Status $StatusFile -Log $LogFile -Plugins $PluginCheck -UvExe $Uv -Silent:$Quiet)
