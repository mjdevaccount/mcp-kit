# _desktop_tasks.ps1 -- the Claude desktop app's scheduled tasks, judged against a tracked list.
#
# WHY, 2026-11-11. Windows Task Scheduler is not the only scheduler on this workstation: the Claude
# desktop app runs its own (~/.claude/scheduled-tasks/<id>/SKILL.md, registered in the app's
# scheduled-tasks.json under %APPDATA%\Claude\claude-code-sessions\<account>\<org>\). Nothing read
# it, so `research-radar` vanished from it for 8 days in October unseen, and on 2026-11-10 the
# Notion Research Radar moved onto it (notion-radar-daily/-weekly/-sunday).
#
# The DECLARATION is scripts/desktop-tasks.json (tracked). Per declared task: present, enabled,
# same cron, SKILL.md on disk, and fired inside its max_silence_h -- a desktop task only fires while
# the app is open, so "the workstation app was closed for three days" lands here too. An enabled
# recurring task that is NOT declared is reported with no registrar, the same "no record of how it
# was set up" defect this audit exists for. One-shots (fireAt, no cron) are ignored.
#
# Dot-sourced by task-registry-audit.ps1; its findings ride that audit's status file and the
# brief's TASK-REG line. A registry that cannot be found or parsed THROWS: the caller records
# cannot_scan and exits 2 -- a checker that cannot reach the file must not call the tasks gone.

# pwsh 7's ConvertFrom-Json turns an ISO string into a [datetime]; 5.1 leaves it a string. Both
# editions run this (CI tests both), so every timestamp goes through here.
function ConvertTo-UtcTime($v) {
    if ($null -eq $v -or '' -eq $v) { return $null }
    if ($v -is [datetime]) { return $v.ToUniversalTime() }
    [datetime]::Parse([string]$v, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
}

function Read-DesktopTaskRegistry([string]$Glob) {
    $files = @(Get-ChildItem -Path $Glob -ErrorAction SilentlyContinue)
    if (-not $files) { throw "no Claude desktop scheduled-tasks.json matches $Glob" }
    $live = @{}
    foreach ($f in $files) {
        $d = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $d.scheduledTasks) { throw "$($f.FullName) has no scheduledTasks list" }
        foreach ($t in @($d.scheduledTasks)) {
            if (-not $t.id) { continue }
            # Two accounts may both carry an id: the most recently fired copy is the live one.
            $prev = $live[[string]$t.id]
            if ($prev -and (ConvertTo-UtcTime $prev.lastRunAt) -gt (ConvertTo-UtcTime $t.lastRunAt)) { continue }
            $live[[string]$t.id] = $t
        }
    }
    $live
}

function Get-DesktopTaskIssues {
    # Pure: declared list + live map + now -> finding objects in task-registry-audit's shape.
    param([object[]]$Declared, [hashtable]$Live, [datetime]$NowUtc,
          [scriptblock]$FileExists = { param($p) Test-Path -LiteralPath $p })
    $out = @()
    $ids = @{}
    foreach ($want in $Declared) {
        $id = [string]$want.id
        $ids[$id] = $true
        $t = $Live[$id]
        $issues = @()
        $last = '(never)'
        if (-not $t) {
            $issues += 'DELETED from the Claude desktop scheduler (declared in desktop-tasks.json)'
        } else {
            if (-not $t.enabled) { $issues += 'disabled' }
            if ([string]$t.cronExpression -ne [string]$want.cron) {
                $issues += "schedule drift: live '$($t.cronExpression)' vs declared '$($want.cron)'"
            }
            if ($t.filePath -and -not (& $FileExists ([string]$t.filePath))) { $issues += "SKILL.md missing at $($t.filePath)" }
            $since = $null
            if ($t.lastRunAt) {
                $since = ConvertTo-UtcTime $t.lastRunAt
                $last = $since.ToString('yyyy-MM-dd HH:mm')
            } elseif ($t.createdAt) {
                $since = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$t.createdAt).UtcDateTime
            }
            if ($since -and $t.enabled) {
                $h = ($NowUtc - $since).TotalHours
                if ($h -gt [double]$want.max_silence_h) {
                    $issues += ('has not fired in {0:N0}h (declared max {1}h) - a desktop task only fires while the Claude app is open' -f $h, $want.max_silence_h)
                }
            }
        }
        if ($issues) {
            $out += [pscustomobject]@{ task = "desktop:$id"; state = $(if ($t) { if ($t.enabled) { 'Enabled' } else { 'Disabled' } } else { 'Absent' })
                                       registrar = 'desktop-tasks.json'; last_run = $last; last_result = $null
                                       issues = ($issues -join '; ') }
        }
    }
    foreach ($id in ($Live.Keys | Sort-Object)) {
        $t = $Live[$id]
        if ($ids[$id] -or -not $t.enabled -or -not $t.cronExpression) { continue }
        $out += [pscustomobject]@{ task = "desktop:$id"; state = 'Enabled'; registrar = $null
                                   last_run = $(if ($t.lastRunAt) { (ConvertTo-UtcTime $t.lastRunAt).ToString('yyyy-MM-dd HH:mm') } else { '(never)' }); last_result = $null
                                   issues = 'recurring desktop task not declared in scripts/desktop-tasks.json' }
    }
    $out  # unrolled on purpose: callers wrap in @(), and ,@() would count as one finding
}

function Get-DesktopTaskFindings([string]$Glob, [string]$DeclFile) {
    $decl = Get-Content -LiteralPath $DeclFile -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if (-not $decl.tasks) { throw "$DeclFile declares no tasks" }
    $live = Read-DesktopTaskRegistry -Glob $Glob
    Get-DesktopTaskIssues -Declared @($decl.tasks) -Live $live -NowUtc ([datetime]::UtcNow)
}
