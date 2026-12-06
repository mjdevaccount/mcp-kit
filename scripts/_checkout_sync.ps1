# _checkout_sync.ps1 -- Sync-Checkout, the ONE fast-forward gate for a checkout that scheduled
# code runs from. Callers: checkout-sync.ps1 (the scheduled task, over a consumer's list file) and
# any script that must sync one checkout right before it runs.
#
# LOAD IT WITH THIS LINE (the same fail-closed shape as _native.ps1's):
#
#     try { . (Join-Path $PSScriptRoot '_checkout_sync.ps1'); $null = Get-Command Sync-Checkout -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _checkout_sync.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
#
# THE RULE: fetch origin/<branch>, then fast-forward ONLY a checkout that is on <branch>, has no
# TRACKED changes, and has no commit origin lacks. Anything else is someone's work and is left
# exactly as found -- no stash, no reset, no branch switch -- and the REASON is returned, because
# a refusal nobody hears is a merged fix that silently never runs. Untracked files do not block
# (they are not "changes"); if one would be overwritten, git refuses the merge and that reason
# rides out as 'ff-failed'.
#
# WHY A HELPER. The same gate written inline in two scripts drifts; one copy does not. A checkout
# that silently sits commits behind runs code that was never merged -- and merged fixes that never
# run -- so the gate lives in one place and every refusal carries its reason.
#
# Only function definitions below, plus the one load line Invoke-Native requires at top level
# (native-call-lint.ps1 N3). Top-level code here runs in every CALLER'S scope when dot-sourced.
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }

function Sync-Checkout {
    # Returns one object. state is exactly one of:
    #   current       on <branch>, level with origin, no tracked changes: what runs here is merged
    #   synced        fast-forwarded from .before to .after
    #   wrong-branch  not on <branch> (or detached): whatever runs from here is not merged code
    #   diverged      on <branch>, carrying local commits origin lacks (behind or level)
    #   dirty         on <branch>, with tracked changes (behind or level)
    # A LEVEL checkout with local commits or edits is reported too: nothing was refused, but the
    # scheduled tasks run code that never merged, which is this file's whole subject (review).
    #   ff-failed     every precondition held and git still refused (an untracked file in the
    #                 way, a lock held by a concurrent git) -- .reason has git's last line
    #   blind         could not look: not a checkout, fetch failed, or git could not compare.
    #                 behind/ahead stay -1, never 0: unknown is not current.
    # -NoMerge reports what WOULD happen (state 'behind' where a sync would have run) and moves
    # nothing; the selftest uses it to prove the read side alone.
    param([Parameter(Mandatory = $true)][string]$Repo, [string]$Branch = 'main', [int]$FetchTimeoutSeconds = 120, [switch]$NoMerge)
    $r = [pscustomobject][ordered]@{
        repo = $Repo; state = 'blind'; reason = ''; branch = ''; before = ''; after = ''
        behind = -1; ahead = -1; dirty = -1; oldest_unapplied = ''
    }
    $text = { param($res) ((@($res.Out) -join "`n").Trim()) }
    # stderr first: `rev-parse HEAD` in a repo with no commits prints the literal word HEAD to
    # stdout ahead of git's real complaint.
    $first = { param($res) [string](@(@($res.Err) + @($res.All) | Where-Object { $_ }) | Select-Object -First 1) }
    $up = "origin/$Branch"

    $head = Invoke-Native { git -C $Repo rev-parse HEAD }
    if ($head.Rc -ne 0) { $r.reason = "not a readable git checkout: $(& $first $head)"; return $r }
    $r.before = & $text $head
    $r.after = $r.before

    # BOUNDED: a fetch waiting on a credential prompt or a dead remote would otherwise hold the
    # task until Task Scheduler's limit kills it, and a killed run writes no status at all.
    $env:GIT_TERMINAL_PROMPT = '0'
    # A RESOLVED git: Invoke-NativeBounded starts a process by path, not through PowerShell's lookup.
    $git = [string](@(Get-Command git -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1 -ExpandProperty Source)
    if (-not $git) { $r.reason = 'git is not on PATH'; return $r }
    # AN EXPLICIT REFSPEC: `fetch origin main` updates origin/main only when remote.origin.fetch
    # happens to cover it, and where it does not, a stale origin/main reads as "current" (review).
    $refspec = "+refs/heads/${Branch}:refs/remotes/origin/${Branch}"
    $fetch = Invoke-NativeBounded -FilePath $git -ArgumentList @('-C', $Repo, 'fetch', '--quiet', 'origin', $refspec) -TimeoutSeconds $FetchTimeoutSeconds
    if ($fetch.Rc -ne 0) {
        $why = if ($fetch.TimedOut) { "killed after ${FetchTimeoutSeconds}s" } else { "rc $($fetch.Rc)" }
        $r.reason = "git fetch origin $Branch failed ($why): $(& $first $fetch)"
        return $r
    }
    $lr = Invoke-Native { git -C $Repo rev-list --left-right --count "HEAD...$up" }
    $counts = @((& $text $lr) -split '\s+' | Where-Object { $_ -match '^\d+$' })
    if ($lr.Rc -ne 0 -or $counts.Count -ne 2) { $r.reason = "cannot compare HEAD with ${up}: $(& $first $lr)"; return $r }
    $st = Invoke-Native { git -C $Repo status --porcelain --untracked-files=no }
    if ($st.Rc -ne 0) { $r.reason = "git status failed: $(& $first $st)"; return $r }
    $r.ahead = [int]$counts[0]
    $r.behind = [int]$counts[1]
    $r.dirty = @($st.Out | Where-Object { $_ }).Count
    $r.branch = & $text (Invoke-Native { git -C $Repo branch --show-current })
    if ($r.behind -gt 0) {
        # The committer date of the OLDEST merge HEAD lacks: how long a merged fix has not been
        # running here. A property of origin's history, so no state file has to remember it.
        $old = Invoke-Native { git -C $Repo log --reverse --format=%cI "HEAD..$up" }
        $r.oldest_unapplied = [string](@($old.Out | Where-Object { $_ }) | Select-Object -First 1)
    }

    $why = @()
    if ($r.branch -ne $Branch) {
        $why += if ($r.branch) { "on '$($r.branch)', not $Branch" } else { "detached HEAD, not $Branch" }
    }
    if ($r.ahead -gt 0) { $why += "$($r.ahead) local commit(s) $up lacks" }
    if ($r.dirty -gt 0) { $why += "$($r.dirty) tracked change(s)" }
    if ($r.behind -eq 0 -and -not $why) { $r.state = 'current'; return $r }
    if ($why) {
        $r.state = if ($r.branch -ne $Branch) { 'wrong-branch' } elseif ($r.ahead -gt 0) { 'diverged' } else { 'dirty' }
        $r.reason = $why -join '; '
        return $r
    }
    if ($NoMerge) { $r.state = 'behind'; $r.reason = '-NoMerge'; return $r }

    # A fast-forward that dies part-way (a file held open on Windows) leaves HEAD unmoved and some
    # files rewritten; the NEXT run reads that as 'dirty' -- still a finding, with a reason that is
    # git's leftover rather than someone's work. Not handled further: no tracked file here is held.
    $ff = Invoke-Native { git -C $Repo merge --ff-only --quiet $up }
    if ($ff.Rc -ne 0) {
        $r.state = 'ff-failed'
        $r.reason = "git merge --ff-only $up failed (rc $($ff.Rc)): $([string](@($ff.All | Where-Object { $_ }) | Select-Object -Last 1))"
        return $r
    }
    $r.after = & $text (Invoke-Native { git -C $Repo rev-parse HEAD })
    $left = Invoke-Native { git -C $Repo rev-list --count "HEAD..$up" }
    $r.behind = if ($left.Rc -eq 0) { [int](& $text $left) } else { -1 }
    $r.state = 'synced'
    return $r
}

function Sync-PinnedCheckout {
    # A checkout that runs a PINNED sha, not a branch tip: a catalog a consumer consumes by source
    # (`<tag> <sha>` in a pin file the consumer's own checkout carries). Moves it to the pin,
    # DETACHED, only when it has no tracked changes; anything else is left exactly as found and
    # returned with the reason. Returns Sync-Checkout's object shape (.branch holds the pin), state:
    #   current    HEAD is the pinned sha, no tracked changes
    #   synced     moved from .before to .after (the pinned sha)
    #   dirty      tracked changes: someone's work, never overwritten (HEAD on the pin or not)
    #   ff-failed  the pinned sha is not in the checkout after a fetch, or the checkout refused
    #   blind      could not look: no checkout, or the pin file is missing or not `<tag> <40-hex sha>`
    # WHY. A consumer that bumps its pin and runs the catalog from a checkout nobody moved runs code
    # its pin does not name -- and the consumer's own load-time refusal turns every task into
    # "did not look" until something moves it. This is that something.
    param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][string]$PinFile, [int]$FetchTimeoutSeconds = 120)
    $r = [pscustomobject][ordered]@{
        repo = $Repo; state = 'blind'; reason = ''; branch = ''; before = ''; after = ''
        behind = -1; ahead = -1; dirty = -1; oldest_unapplied = ''
    }
    $text = { param($res) ((@($res.Out) -join "`n").Trim()) }
    $first = { param($res) [string](@(@($res.Err) + @($res.All) | Where-Object { $_ }) | Select-Object -First 1) }
    if (-not (Test-Path -LiteralPath $PinFile)) { $r.reason = "no pin file at $PinFile"; return $r }
    $pin = @(([IO.File]::ReadAllText($PinFile)).Trim() -split '\s+')
    if ($pin.Count -ne 2 -or $pin[1] -notmatch '^[0-9a-f]{40}$') { $r.reason = "pin file $PinFile is not '<tag> <40-hex sha>'"; return $r }
    $sha = $pin[1]
    $r.branch = "pin $($pin[0]) $($sha.Substring(0, 7))"
    $head = Invoke-Native { git -C $Repo rev-parse HEAD }
    if ($head.Rc -ne 0) { $r.reason = "not a readable git checkout: $(& $first $head)"; return $r }
    $r.before = & $text $head
    $r.after = $r.before
    $st = Invoke-Native { git -C $Repo status --porcelain --untracked-files=no }
    if ($st.Rc -ne 0) { $r.reason = "git status failed: $(& $first $st)"; return $r }
    $r.dirty = @($st.Out | Where-Object { $_ }).Count
    if ($r.dirty -gt 0) { $r.state = 'dirty'; $r.reason = "$($r.dirty) tracked change(s)"; return $r }
    if ($r.before -eq $sha) { $r.state = 'current'; $r.behind = 0; $r.ahead = 0; return $r }
    $have = Invoke-Native { git -C $Repo cat-file -e "$sha^{commit}" }
    if ($have.Rc -ne 0) {
        $env:GIT_TERMINAL_PROMPT = '0'
        $git = [string](@(Get-Command git -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1 -ExpandProperty Source)
        if (-not $git) { $r.reason = 'git is not on PATH'; return $r }
        $fetch = Invoke-NativeBounded -FilePath $git -ArgumentList @('-C', $Repo, 'fetch', '--quiet', '--tags', 'origin') -TimeoutSeconds $FetchTimeoutSeconds
        if ($fetch.Rc -ne 0) {
            $why = if ($fetch.TimedOut) { "killed after ${FetchTimeoutSeconds}s" } else { "rc $($fetch.Rc)" }
            $r.reason = "git fetch origin failed ($why): $(& $first $fetch)"
            return $r
        }
        $have = Invoke-Native { git -C $Repo cat-file -e "$sha^{commit}" }
        if ($have.Rc -ne 0) { $r.state = 'ff-failed'; $r.reason = "the pinned sha $sha is not on origin"; return $r }
    }
    $co = Invoke-Native { git -C $Repo -c advice.detachedHead=false checkout --quiet --detach $sha }
    if ($co.Rc -ne 0) {
        $r.state = 'ff-failed'
        $r.reason = "git checkout --detach $($sha.Substring(0, 7)) failed (rc $($co.Rc)): $([string](@($co.All | Where-Object { $_ }) | Select-Object -Last 1))"
        return $r
    }
    $r.after = & $text (Invoke-Native { git -C $Repo rev-parse HEAD })
    $r.behind = 0; $r.ahead = 0
    $r.state = if ($r.after -eq $sha) { 'synced' } else { 'ff-failed' }
    if ($r.state -eq 'ff-failed') { $r.reason = "after checkout HEAD is $($r.after), not the pin" }
    return $r
}
