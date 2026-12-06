# docker-desktop-start.ps1 -- start Docker Desktop from the REAL user context, never from a session.
#
# WHY IT EXISTS (proven 2026-11-25). A Claude desktop session runs inside the Claude app's MSIX
# container, which overlays %LOCALAPPDATA% (Temp excepted). Through that overlay an AF_UNIX socket
# FILE can be neither opened nor deleted (Win32 error 1920, "The file cannot be accessed by the
# system"). Docker Desktop removes its stale sockets (Docker\run\dockerInference,
# docker-secrets-engine\engine.sock) before it listens, so a Docker Desktop started BY A SESSION --
# Start-Process, `docker desktop start`, `docker desktop restart`, the exe by path -- dies there
# whenever one is left over and shows a Quit / "Reset to factory defaults" dialog. All 11 retained
# backend crashes (11-20, 11-23, 11-25) are this. Started by the Task Scheduler service (parent
# svchost, outside the container) it removes the sockets itself and is up in ~10 s.
#
# So this is the ONE way a session starts Docker Desktop: a one-shot INTERACTIVE scheduled task
# that runs the exe, registered, started and unregistered here. A consumer's tool-use guard can
# refuse the in-session shapes and name this file.
#
# Libraries checked: `docker desktop start` (the Docker CLI's own verb) is exactly the call that
# fails in-container, and Docker ships no out-of-process starter. The Task Scheduler hop is the
# only custom part; the ScheduledTasks module that ships with Windows does it.
#
# WHAT IT DOES, in order:
#   1. `docker version` already names a SERVER  -> print it, exit 0. Nothing is started.
#   2. The task already exists                  -> another run is in flight: exit 2. The task IS the
#      lock, because Task Scheduler is the one namespace a session inside the container and a
#      terminal outside it both see. Its Description carries the owner's pid and the moment the
#      OWNER's own run must be over (`expires`, from the owner's -TimeoutSec, not this run's). Past
#      that moment, or with the owner process gone (a run the harness killed at its tool timeout
#      never reaches `finally`), it is a dead run's leftover: removed, said, logged, and replaced.
#      A task of that name whose Description this script did not write is someone else's: exit 2,
#      and it is left exactly as it was.
#   3. Register (never -Force: a lost race must fail, not steal), start, then poll `docker version`
#      every -PollSec until -TimeoutSec. Each probe is itself bounded (-ProbeSec, then killed).
#   4. ALWAYS unregister the task it registered -- on success, timeout, error and Ctrl+C alike.
#      Unregistering does not stop the Docker Desktop it launched.
#   5. Engine never answered -> exit 1 with the reason, the task's last result and the head of
#      Docker's own backend.error.json. That file is READ; no socket file and nothing else under
#      %LOCALAPPDATA%\Docker is opened, listed or deleted here, on any path.
#
# TELEMETRY. One JSON line per run appended to ~/.claude/docker-desktop-start.jsonl (-LogFile):
# ts, result, rc, seconds, server, reason, leftover, removed_leftover. A log that cannot be written
# is a stderr line, never a changed exit code. The CALLER is the watcher: every failure exits
# nonzero with its reason on stderr. A run KILLED from outside writes no line; the NEXT run's line
# names the task it left (`removed_leftover`), which is where that failure lands.
#
# KNOWN LIMIT. "Up" is whatever engine the docker CLI's current context answers for. With
# DOCKER_HOST or a non-default context aimed at another machine, that machine's server reads as up.
#
# -TimeoutSec defaults to 75 so the WHOLE run (first probe + poll + last probe, each probe bounded
# by -ProbeSec) ends inside the 120 s a Bash/PowerShell tool call is given by default. Pass a longer
# one only together with a longer tool timeout.
#
# Exit: 0 the engine is up (already, or after this run)
#       1 Docker Desktop was started and the engine did not answer within -TimeoutSec
#       2 could not start it (no docker CLI, no exe, another run in flight, a task of that name
#         that is not this script's, the task was refused)
#   docker-desktop-start.ps1                    start if needed, wait up to 75 s
#   docker-desktop-start.ps1 -TimeoutSec 300    a cold WSL boot (give the tool call 360 s)
#   docker-desktop-start.ps1 -SelfTest          every branch against stubbed seams, then the REAL
#                                               seams against a one-shot task that runs hostname.exe;
#                                               never Docker, never anything under %LOCALAPPDATA%
#
# ASCII ONLY: no BOM, so PS 5.1 reads this file as cp1252.
param(
    [int]$TimeoutSec = 75,
    [int]$PollSec = 3,
    [int]$ProbeSec = 10,
    [string]$DockerExe = 'C:\Program Files\Docker\Docker\Docker Desktop.exe',
    [string]$TaskName = 'claude-docker-start-oneshot',
    [string]$LogFile = "$env:USERPROFILE\.claude\docker-desktop-start.jsonl",
    [string]$BackendError = "$env:LOCALAPPDATA\Docker\backend.error.json",
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'
# What the Description of a task THIS script registered opens with. Invoke-DockerDesktopStart tells
# its own lock from someone else's task by it, and -SelfTest holds the real Task Scheduler round
# trip to it.
$TaskMark = 'docker-desktop-start.ps1 one-shot;'

# -> @{ Version; Why; Cli }. Version is the SERVER's, $null when no engine answered. Cli is $false
# when the client itself could not be started. NOT Invoke-Native: that helper cannot bound a call,
# and a `docker version` against a half-started backend blocks on the named pipe for minutes --
# the poll's bound would then be whatever one probe took. Nothing is redirected to a file and no
# shell is involved; the process is killed at -ProbeSec.
function Get-EngineVersion {
    param([int]$ProbeSec = 10, [string]$Cli = 'docker', [string]$Arguments = 'version --format {{.Server.Version}}')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Cli
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    try { $p = [System.Diagnostics.Process]::Start($psi) }
    catch { return @{ Version = $null; Why = "the docker CLI could not be started: $($_.Exception.Message)"; Cli = $false } }
    $out = $p.StandardOutput.ReadToEndAsync()
    $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($ProbeSec * 1000)) {
        try { $p.Kill() } catch { }
        return @{ Version = $null; Why = "docker version did not answer in $ProbeSec s (killed)"; Cli = $true }
    }
    # The streams are read with a bound too: a grandchild holding the pipe open would keep an
    # unbounded read (and the parameterless WaitForExit) waiting long after the CLI itself exited.
    $v = ''; if ($out.Wait(2000)) { $v = ([string]$out.Result).Trim() }
    if ($p.ExitCode -eq 0 -and $v -match '^\d+\.\d+') { return @{ Version = $v; Why = ''; Cli = $true } }
    $text = ''; if ($err.Wait(2000)) { $text = [string]$err.Result }
    $first = @($text -split "`r?`n" | Where-Object { $_.Trim() })[0]
    return @{ Version = $null; Why = ("docker version rc={0}: {1}" -f $p.ExitCode, $first).Trim(); Cli = $true }
}

# The seams. Everything that touches the machine goes through one of these, so -SelfTest can
# replace all of them and prove every branch without a task, a process or a clock.
function Get-RealSeams {
    param([int]$ProbeSec, [string]$Cli = 'docker', [string]$Arguments = 'version --format {{.Server.Version}}')
    # The probe function is CAPTURED, never named inside the closure: a closure resolves commands
    # in its own module scope, where a function defined by a script run with `&` or by path (not
    # -File) does not exist. Named, every `& .\docker-desktop-start.ps1` died on its first probe with
    # "Get-EngineVersion is not recognized" -- engine up or not (review, 2026-11-25).
    $probe = ${function:Get-EngineVersion}
    return @{
        Probe      = { & $probe -ProbeSec $ProbeSec -Cli $Cli -Arguments $Arguments }.GetNewClosure()
        OwnerAlive = { param($id)
            $p = Get-Process -Id $id -ErrorAction SilentlyContinue
            return [bool]($p -and $p.ProcessName -match '^(powershell|pwsh)') }
        ExeExists  = { param($exe) Test-Path -LiteralPath $exe -PathType Leaf }
        # EVERY ScheduledTasks call carries -ErrorAction Stop. Those cmdlets are module functions:
        # they read $ErrorActionPreference from the GLOBAL scope, and this file's 'Stop' is global
        # only under -File. Run with `&` or by path, a Register-ScheduledTask that lost the race
        # printed its error and RETURNED -- the run then started, and removed, the other run's task
        # (found by -SelfTest's real-seam case, 2026-11-25).
        TaskGet    = { param($name)
            try { $t = Get-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction SilentlyContinue } catch { $t = $null }
            if ($t) { return @{ Description = [string]$t.Description } }
            return $null }
        TaskCreate = { param($name, $exe, $desc)
            $action    = New-ScheduledTaskAction -Execute $exe -ErrorAction Stop
            $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited -ErrorAction Stop
            $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -ErrorAction Stop
            $task = New-ScheduledTask -Action $action -Principal $principal -Settings $settings -Description $desc -ErrorAction Stop
            Register-ScheduledTask -TaskName $name -TaskPath '\' -InputObject $task -ErrorAction Stop | Out-Null }
        TaskRun    = { param($name) Start-ScheduledTask -TaskName $name -TaskPath '\' -ErrorAction Stop }
        TaskResult = { param($name) [long](Get-ScheduledTaskInfo -TaskName $name -TaskPath '\' -ErrorAction Stop).LastTaskResult }
        TaskRemove = { param($name) Unregister-ScheduledTask -TaskName $name -TaskPath '\' -Confirm:$false -ErrorAction Stop }
        Sleep      = { param($s) Start-Sleep -Seconds $s }
        Now        = { [DateTime]::UtcNow }
        ErrorHead  = { param($path)
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
            return @{ Written = (Get-Item -LiteralPath $path).LastWriteTimeUtc
                      Lines   = @(Get-Content -LiteralPath $path -TotalCount 12) } }
    }
}

# The whole decision, as a function of its seams.
# -> @{ Rc; Result; Reason; Server; Seconds; Leftover; Lines }
function Invoke-DockerDesktopStart {
    param([hashtable]$S, [int]$TimeoutSec, [int]$PollSec, [string]$DockerExe, [string]$TaskName, [string]$BackendError, [int]$ProbeSec = 10)
    $began = & $S.Now
    $lines = New-Object System.Collections.Generic.List[string]
    $r = @{ Rc = 2; Result = 'error'; Reason = ''; Server = ''; Seconds = 0.0; Leftover = $false; Removed = ''; Lines = $lines }
    $registered = $false
    $done = { param($rc, $result, $reason)
        $r.Rc = $rc; $r.Result = $result; $r.Reason = $reason
        $r.Seconds = [Math]::Round(((& $S.Now) - $began).TotalSeconds, 1) }
    try {
        $probe = & $S.Probe
        if ($probe.Version) {
            $r.Server = $probe.Version
            $lines.Add("docker-desktop-start: engine already up (server $($probe.Version)) -- nothing started")
            & $done 0 'already-up' ''; return $r
        }
        if (-not $probe.Cli) { & $done 2 'no-cli' $probe.Why; return $r }
        if (-not (& $S.ExeExists $DockerExe)) { & $done 2 'no-exe' "MISSING $DockerExe"; return $r }

        # The task is the lock. A live one is another run; a dead one is debris. LIVE = its own
        # expiry stamp is still ahead AND its owner process is still there.
        # ...and only a task THIS SCRIPT wrote is either. One of that name whose Description does
        # not open with the prefix written below is someone else's: it is never removed, and the
        # run stops. The debris test used to read only the stamps, so a foreign task -- no stamp --
        # was "a dead run's leftover" and was unregistered (review, 2026-11-25).
        $own = $TaskMark
        $existing = & $S.TaskGet $TaskName
        if ($existing) {
            $d = [string]$existing.Description
            if (-not $d.StartsWith($own, [StringComparison]::Ordinal)) {
                & $done 2 'foreign-task' "a scheduled task named '$TaskName' exists and this script did not register it (its description is not '$own ...': '$d'). It is left alone and this run started nothing; remove it by hand or pass another -TaskName"
                return $r
            }
            $expires = $null; $owner = 0
            if ($d -match 'expires (\S+Z)') {
                try { $expires = [DateTime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal) } catch { $expires = $null }
            }
            if ($d -match 'pid (\d+)') { $owner = [int]$Matches[1] }
            $now = & $S.Now
            if (-not $expires) { $dead = 'it carries no expiry stamp' }
            elseif ($now -ge $expires) { $dead = "it expired at $($expires.ToString('yyyy-MM-ddTHH:mm:ssZ'))" }
            elseif ($owner -gt 0 -and -not (& $S.OwnerAlive $owner)) { $dead = "its owner pid $owner is gone" }
            else { $dead = '' }
            if (-not $dead) {
                & $done 2 'in-flight' "another run is in flight: task '$TaskName' is held by pid $owner until $($expires.ToString('yyyy-MM-ddTHH:mm:ssZ')). Wait for it; this run started nothing"
                return $r
            }
            $lines.Add("docker-desktop-start: removing a dead run's leftover task '$TaskName' ($dead): $d")
            $r.Removed = "$dead; $d"
            & $S.TaskRemove $TaskName
        }

        $stamp = 'yyyy-MM-ddTHH:mm:ssZ'
        $expiry = $began.AddSeconds($TimeoutSec + 2 * $ProbeSec + $PollSec + 30)
        $desc = "$own started $($began.ToString($stamp)) pid $PID expires $($expiry.ToString($stamp))"
        try { & $S.TaskCreate $TaskName $DockerExe $desc }
        catch { & $done 2 'register-failed' "could not register task '$TaskName' (a run that won the race, or Task Scheduler refused): $($_.Exception.Message)"; return $r }
        $registered = $true
        try { & $S.TaskRun $TaskName }
        catch { & $done 2 'start-failed' "task '$TaskName' registered but would not start: $($_.Exception.Message)"; return $r }

        $deadline = (& $S.Now).AddSeconds($TimeoutSec)
        do {
            & $S.Sleep $PollSec
            $probe = & $S.Probe
        } while (-not $probe.Version -and (& $S.Now) -lt $deadline)

        if ($probe.Version) {
            $r.Server = $probe.Version
            & $done 0 'started' ''
            $lines.Add("docker-desktop-start: engine up (server $($probe.Version)) after $($r.Seconds) s")
            return $r
        }
        $last = 'unreadable'
        try { $last = '0x{0:X}' -f (& $S.TaskResult $TaskName) } catch { }
        # 0x41301 = the task is still running: Docker Desktop is alive and its engine is not.
        & $done 1 'timeout' "the engine did not answer within $TimeoutSec s (last probe: $($probe.Why); task last result $last)"
        $head = $null
        try { $head = & $S.ErrorHead $BackendError } catch { $lines.Add("  $BackendError unreadable: $($_.Exception.Message)") }
        if ($head) {
            $when = if ($head.Written -ge $began) { 'DURING this run' } else { 'BEFORE this run -- an earlier crash, not this one' }
            $lines.Add("  $BackendError (written $($head.Written.ToString('yyyy-MM-ddTHH:mm:ssZ')), $when):")
            foreach ($l in $head.Lines) { $t = [string]$l; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) + '...' }; $lines.Add("    $t") }
        } elseif ($null -eq $head) { $lines.Add("  no $BackendError -- Docker Desktop recorded no backend crash") }
        return $r
    }
    catch { & $done 2 'error' "crashed before finishing: $($_.Exception.Message)"; return $r }
    finally {
        if ($registered) {
            try { & $S.TaskRemove $TaskName }
            catch {
                $r.Leftover = $true
                $lines.Add("docker-desktop-start: LEFTOVER -- task '$TaskName' could not be unregistered ($($_.Exception.Message)); the next run removes it once it is stale")
            }
        }
    }
}

# One JSON line per run, no BOM. Never throws: a log that cannot be written must not change the verdict.
function Write-RunLog {
    param([string]$Path, [hashtable]$R)
    try {
        $row = [ordered]@{
            ts = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'); result = $R.Result; rc = $R.Rc
            seconds = $R.Seconds; server = $R.Server; reason = $R.Reason; leftover = $R.Leftover
            removed_leftover = [string]$R.Removed; pid = $PID
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
        [IO.File]::AppendAllText($Path, (($row | ConvertTo-Json -Compress) + "`n"), (New-Object Text.UTF8Encoding $false))
        return $true
    } catch {
        [Console]::Error.WriteLine("docker-desktop-start: run NOT logged to $Path ($($_.Exception.Message))")
        return $false
    }
}

if ($SelfTest) {
    $fails = New-Object System.Collections.Generic.List[string]
    # A fake machine: a clock the Sleep seam advances, a probe that answers on its Nth call, and
    # counters for every task operation.
    function New-Fake {
        param([int]$UpOnProbe = 0, [bool]$Cli = $true, [bool]$Exe = $true, $Existing = $null,
              [string]$ThrowOn = '', [long]$TaskResult = 0x41301, $Head = $null, [bool]$OwnerAlive = $true)
        $st = @{ Clock = [DateTime]::new(2026, 11, 25, 12, 0, 0, [DateTimeKind]::Utc); Probes = 0; Created = 0; Ran = 0
                 Removed = 0; Sleeps = 0; Desc = ''; UpOnProbe = $UpOnProbe; Cli = $Cli; Exe = $Exe
                 Existing = $Existing; ThrowOn = $ThrowOn; TaskResult = $TaskResult; Head = $Head
                 OwnerAlive = $OwnerAlive; Asked = 0 }
        $seams = @{
            Probe      = { $st.Probes++
                if (-not $st.Cli) { return @{ Version = $null; Why = 'the docker CLI could not be started: stub'; Cli = $false } }
                if ($st.UpOnProbe -gt 0 -and $st.Probes -ge $st.UpOnProbe) { return @{ Version = '29.6.2'; Why = ''; Cli = $true } }
                return @{ Version = $null; Why = 'docker version rc=1: stub pipe not found'; Cli = $true } }.GetNewClosure()
            ExeExists  = { param($exe) $st.Exe }.GetNewClosure()
            OwnerAlive = { param($id) $st.Asked = $id; $st.OwnerAlive }.GetNewClosure()
            TaskGet    = { param($name) $st.Existing }.GetNewClosure()
            TaskCreate = { param($name, $exe, $desc) if ($st.ThrowOn -eq 'create') { throw 'stub: already exists' }; $st.Created++; $st.Desc = $desc }.GetNewClosure()
            TaskRun    = { param($name) if ($st.ThrowOn -eq 'run') { throw 'stub: refused' }; $st.Ran++ }.GetNewClosure()
            TaskResult = { param($name) $st.TaskResult }.GetNewClosure()
            TaskRemove = { param($name) $st.Removed++; if ($st.ThrowOn -eq 'remove') { throw 'stub: access denied' } }.GetNewClosure()
            Sleep      = { param($s) $st.Sleeps++; $st.Clock = $st.Clock.AddSeconds($s) }.GetNewClosure()
            Now        = { $st.Clock }.GetNewClosure()
            ErrorHead  = { param($path) $st.Head }.GetNewClosure()
        }
        return @{ St = $st; Seams = $seams }
    }
    function Invoke-Case {
        param($Fake, [int]$Timeout = 30)
        return Invoke-DockerDesktopStart -S $Fake.Seams -TimeoutSec $Timeout -PollSec 3 -DockerExe 'X:\Docker Desktop.exe' -TaskName 't-oneshot' -BackendError 'X:\backend.error.json'
    }
    function Assert-That { param([bool]$Ok, [string]$What) if (-not $Ok) { $fails.Add($What) } }

    # 1. already up: exit 0 and NOTHING is registered, started or removed (the idempotent path)
    $f = New-Fake -UpOnProbe 1; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 0 -and $r.Result -eq 'already-up' -and $r.Server -eq '29.6.2') "already-up: got rc=$($r.Rc) $($r.Result)"
    Assert-That ($f.St.Created -eq 0 -and $f.St.Ran -eq 0 -and $f.St.Removed -eq 0) 'already-up touched the task'
    # 2. down, up on the third probe: started, and the task it registered is gone
    $f = New-Fake -UpOnProbe 3; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 0 -and $r.Result -eq 'started' -and $r.Seconds -eq 6) "started: got rc=$($r.Rc) $($r.Result) $($r.Seconds)s"
    Assert-That ($f.St.Created -eq 1 -and $f.St.Ran -eq 1 -and $f.St.Removed -eq 1) 'started: the task was not created, run and removed exactly once'
    # ...and the lock it wrote names its owner and ITS OWN expiry: 30 + 2*10 + 3 + 30 s after the start
    Assert-That ($f.St.Desc -match 'started 2026-11-25T12:00:00Z pid \d+ expires 2026-11-25T12:01:23Z$') "the task description is not the lock stamp: $($f.St.Desc)"
    # 3. never up: exit 1 with a NAMED reason, bounded, task removed, the error head printed
    $head = @{ Written = [DateTime]::new(2026, 11, 25, 12, 0, 5, [DateTimeKind]::Utc); Lines = @('{"error":"remove X: The file cannot be accessed by the system."}', ('y' * 400)) }
    $f = New-Fake -Head $head; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 1 -and $r.Result -eq 'timeout') "timeout: got rc=$($r.Rc) $($r.Result)"
    Assert-That ($r.Reason -match 'did not answer within 30 s' -and $r.Reason -match 'stub pipe not found' -and $r.Reason -match '0x41301') "timeout reason unnamed: $($r.Reason)"
    Assert-That ($f.St.Sleeps -eq 10 -and $r.Seconds -eq 30) "the poll is not bounded by -TimeoutSec: $($f.St.Sleeps) sleeps, $($r.Seconds) s"
    Assert-That ($f.St.Removed -eq 1) 'timeout left the task registered'
    $text = $r.Lines -join "`n"
    Assert-That ($text -match 'cannot be accessed by the system' -and $text -match 'DURING this run') 'timeout did not print the backend.error.json head'
    Assert-That (-not ($r.Lines | Where-Object { $_.Length -gt 320 })) 'a backend.error.json line was not truncated'
    # ...and an error file older than the run is said to be older, not blamed on it
    $f = New-Fake -Head @{ Written = [DateTime]::new(2026, 11, 23, 0, 0, 0, [DateTimeKind]::Utc); Lines = @('old') }; $r = Invoke-Case $f
    Assert-That (($r.Lines -join "`n") -match 'BEFORE this run') 'a stale backend.error.json was blamed on this run'
    $f = New-Fake; $r = Invoke-Case $f
    Assert-That (($r.Lines -join "`n") -match 'recorded no backend crash') 'a missing backend.error.json was not named'
    # 4. registration refused: exit 2, and a task this run did not register is NOT removed
    $f = New-Fake -ThrowOn 'create'; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 2 -and $r.Result -eq 'register-failed' -and $f.St.Removed -eq 0) "register-failed: rc=$($r.Rc) $($r.Result) removed=$($f.St.Removed)"
    # 5. start refused: exit 2, and the task it DID register is removed
    $f = New-Fake -ThrowOn 'run'; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 2 -and $r.Result -eq 'start-failed' -and $f.St.Removed -eq 1) "start-failed: rc=$($r.Rc) $($r.Result) removed=$($f.St.Removed)"
    # 6. a LIVE task = another run in flight: exit 2, nothing created, the other run's task untouched.
    #    Its expiry is the OWNER's (a -TimeoutSec 900 run, 14 minutes out), not this run's 30 s.
    $liveDesc = 'docker-desktop-start.ps1 one-shot; started 2026-11-25T11:59:30Z pid 7 expires 2026-11-25T12:14:00Z'
    $f = New-Fake -Existing @{ Description = $liveDesc }; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 2 -and $r.Result -eq 'in-flight' -and $f.St.Created -eq 0 -and $f.St.Removed -eq 0) "in-flight: rc=$($r.Rc) $($r.Result) created=$($f.St.Created) removed=$($f.St.Removed)"
    Assert-That ($f.St.Asked -eq 7 -and $r.Reason -match 'pid 7 until 2026-11-25T12:14:00Z') "in-flight did not ask after the owner, or did not name it: asked=$($f.St.Asked) $($r.Reason)"
    # 7. DEBRIS is removed, said and logged, then a normal run: the same unexpired task whose owner is
    #    gone (a run killed before its finally), an expired one, the pre-expiry format
    $f = New-Fake -UpOnProbe 2 -OwnerAlive $false -Existing @{ Description = $liveDesc }; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 0 -and $r.Result -eq 'started' -and $f.St.Removed -eq 2 -and $f.St.Created -eq 1) "dead owner: rc=$($r.Rc) $($r.Result) removed=$($f.St.Removed)"
    Assert-That ($r.Removed -match 'owner pid 7 is gone' -and (($r.Lines -join "`n") -match 'leftover')) "a dead owner's task was removed without saying why: $($r.Removed)"
    foreach ($d in 'docker-desktop-start.ps1 one-shot; started 2026-11-25T09:00:00Z pid 7 expires 2026-11-25T09:02:00Z',
                   'docker-desktop-start.ps1 one-shot; started 2026-11-25T11:59:30Z pid 7') {
        $f = New-Fake -UpOnProbe 2 -Existing @{ Description = $d }; $r = Invoke-Case $f
        Assert-That ($r.Rc -eq 0 -and $r.Result -eq 'started' -and $f.St.Removed -eq 2 -and $f.St.Created -eq 1) "stale task '$d': rc=$($r.Rc) $($r.Result) removed=$($f.St.Removed)"
        Assert-That ($r.Removed -and (($r.Lines -join "`n") -match 'leftover')) "stale task '$d' was removed without saying so"
    }
    # 7b. a task of that name this script did NOT write is never debris: exit 2, untouched, named.
    #     No description, someone else's, ours as a substring, and one that only LOOKS stamped.
    foreach ($d in '', 'Nightly image prune', 'not docker-desktop-start.ps1 one-shot; started 2026-11-25T09:00:00Z pid 7 expires 2026-11-25T09:02:00Z',
                   'started 2026-11-25T09:00:00Z pid 7 expires 2026-11-25T09:02:00Z') {
        $f = New-Fake -UpOnProbe 2 -OwnerAlive $false -Existing @{ Description = $d }; $r = Invoke-Case $f
        Assert-That ($r.Rc -eq 2 -and $r.Result -eq 'foreign-task' -and $f.St.Removed -eq 0 -and $f.St.Created -eq 0) "foreign task '$d': rc=$($r.Rc) $($r.Result) removed=$($f.St.Removed) created=$($f.St.Created)"
        Assert-That ($r.Reason -match 'did not register it' -and -not $r.Removed) "foreign task '$d' was not named as someone else's: $($r.Reason)"
    }
    # 8/9. nothing to start with: exit 2 before any task exists
    $f = New-Fake -Exe $false; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 2 -and $r.Result -eq 'no-exe' -and $f.St.Created -eq 0) "no-exe: rc=$($r.Rc) $($r.Result)"
    $f = New-Fake -Cli $false; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 2 -and $r.Result -eq 'no-cli' -and $f.St.Created -eq 0) "no-cli: rc=$($r.Rc) $($r.Result)"
    # 10. the unregister itself fails: the verdict stands and the leftover is SAID
    $f = New-Fake -UpOnProbe 2 -ThrowOn 'remove'; $r = Invoke-Case $f
    Assert-That ($r.Rc -eq 0 -and $r.Leftover -and (($r.Lines -join "`n") -match 'LEFTOVER')) "a failed unregister was silent: rc=$($r.Rc) leftover=$($r.Leftover)"
    # 11. the real probe against real processes: a version, a failure, no CLI, and a hang that is killed
    $p = Get-EngineVersion -Cli 'cmd.exe' -Arguments '/c echo 29.6.2'
    Assert-That ($p.Version -eq '29.6.2' -and $p.Cli) "probe: a version on stdout was not read ($($p.Why))"
    $p = Get-EngineVersion -Cli 'cmd.exe' -Arguments '/c echo pipe not found 1>&2 & exit 1'
    Assert-That (-not $p.Version -and $p.Cli -and $p.Why -match 'rc=1' -and $p.Why -match 'pipe not found') "probe: a failing CLI was not named ($($p.Why))"
    $p = Get-EngineVersion -Cli 'cmd.exe' -Arguments '/c echo Server: not a version'
    Assert-That (-not $p.Version) 'probe: rc 0 with no version on stdout read as an engine'
    $p = Get-EngineVersion -Cli 'no-such-docker-cli-xyz.exe'
    Assert-That (-not $p.Version -and -not $p.Cli) 'probe: a missing CLI was not told apart from a down engine'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p = Get-EngineVersion -ProbeSec 1 -Cli 'cmd.exe' -Arguments '/c ping -n 8 127.0.0.1 >nul'
    Assert-That (-not $p.Version -and $p.Why -match 'did not answer' -and $sw.Elapsed.TotalSeconds -lt 5) "probe: a hung CLI was not bounded ($([int]$sw.Elapsed.TotalSeconds) s, $($p.Why))"
    # 12. the log line: one line of JSON, no BOM, and an unwritable log changes nothing
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("dds-selftest-" + [Guid]::NewGuid().ToString('N'))
    try {
        $log = Join-Path $tmp 'sub\run.jsonl'
        $null = Write-RunLog -Path $log -R @{ Result = 'timeout'; Rc = 1; Seconds = 30.0; Server = ''; Reason = 'r "quoted"'; Leftover = $false; Removed = 'its owner pid 7 is gone; x' }
        $null = Write-RunLog -Path $log -R @{ Result = 'started'; Rc = 0; Seconds = 9.5; Server = '29.6.2'; Reason = ''; Leftover = $false; Removed = '' }
        $bytes = [IO.File]::ReadAllBytes($log)
        $rows = @([IO.File]::ReadAllLines($log))
        Assert-That ($bytes[0] -eq 0x7B) 'the run log starts with a BOM'
        Assert-That ($rows.Count -eq 2) "the run log is not one line per run ($($rows.Count) lines for 2 runs)"
        $row = $rows[0] | ConvertFrom-Json
        Assert-That ($row.result -eq 'timeout' -and $row.rc -eq 1 -and $row.seconds -eq 30 -and $row.ts -match 'Z$' -and $row.removed_leftover -match 'pid 7 is gone') "the run log row lost a field: $($rows[0])"

        # 13. THE REAL SEAMS. Cases 1-10 replace every one of them, so a real seam that cannot even
        # be invoked stayed green: the probe closure that could not find Get-EngineVersion under
        # `& script` (review, 2026-11-25). Built by Get-RealSeams and invoked here, with a stub CLI
        # and a one-shot task of our own that runs hostname.exe -- never Docker's.
        $real = Get-RealSeams -ProbeSec 5 -Cli 'cmd.exe' -Arguments '/c echo 29.6.2'
        $fake = (New-Fake).Seams
        Assert-That (-not (Compare-Object @($real.Keys | Sort-Object) @($fake.Keys | Sort-Object))) "the stubbed seams are not the real ones: real [$(@($real.Keys | Sort-Object) -join ',')] fake [$(@($fake.Keys | Sort-Object) -join ',')]"
        $pr = $null; try { $pr = & $real.Probe } catch { $fails.Add("real Probe seam threw: $($_.Exception.Message)") }
        Assert-That ($pr -and $pr.Version -eq '29.6.2') 'real Probe seam did not return the stub CLI''s version'
        Assert-That ((& $real.ExeExists $PSCommandPath) -and -not (& $real.ExeExists (Join-Path $tmp 'no-such.exe'))) 'real ExeExists seam is wrong'
        Assert-That (((& $real.Now) -is [DateTime]) -and (& $real.Now).Kind -eq [DateTimeKind]::Utc) 'real Now seam is not a UTC DateTime'
        Assert-That ((& $real.OwnerAlive $PID) -and -not (& $real.OwnerAlive 4) -and -not (& $real.OwnerAlive 2147483000)) 'real OwnerAlive seam: this shell must be alive; System (pid 4) and a missing pid must not'
        & $real.Sleep 0
        $ef = Join-Path $tmp 'backend.error.json'
        [IO.File]::WriteAllLines($ef, [string[]](1..15 | ForEach-Object { "line $_" }))
        $eh = & $real.ErrorHead $ef
        Assert-That ($eh -and @($eh.Lines).Count -eq 12 -and $eh.Written -is [DateTime] -and $null -eq (& $real.ErrorHead (Join-Path $tmp 'none.json'))) 'real ErrorHead seam: 12 lines and a stamp for a file, $null for none'
        $tn = 'claude-dds-selftest-' + [Guid]::NewGuid().ToString('N')
        try {
            Assert-That ($null -eq (& $real.TaskGet $tn)) 'real TaskGet seam invented a task'
            # A task of the SAME NAME in another folder is not this script's lock. Without
            # -TaskPath, Get-ScheduledTask and Unregister-ScheduledTask match the name in EVERY
            # folder: the run would read a stranger's task as its own lock, and remove it
            # (review, 2026-11-26). So one is planted in a folder of its own, and must be neither
            # seen nor removed by the seams.
            # (The folder is not NAMED for the task: a task and a folder of one name cannot share a parent.)
            $side = $tn + '-elsewhere'; $folder = '\' + $side + '\'
            $elsewhere = New-ScheduledTask -Action (New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\hostname.exe')) -Description "$TaskMark planted by -SelfTest in another folder"
            Register-ScheduledTask -TaskName $tn -TaskPath $folder -InputObject $elsewhere -ErrorAction Stop | Out-Null
            Assert-That ($null -eq (& $real.TaskGet $tn)) "real TaskGet seam read a task of the same name in ANOTHER folder ($folder) as this script's lock"
            # The description is what the lock IS: the prefix says the task is this script's, the
            # stamps say whether its run is alive. It must come back from Task Scheduler whole.
            $desc = "$TaskMark started 2026-11-25T12:00:00Z pid 1 expires 2026-11-25T12:01:00Z"
            & $real.TaskCreate $tn (Join-Path $env:SystemRoot 'System32\hostname.exe') $desc
            $got = & $real.TaskGet $tn
            Assert-That ($got -and $got.Description -ceq $desc -and $got.Description.StartsWith($TaskMark, [StringComparison]::Ordinal)) "real TaskCreate/TaskGet seams changed the description the lock is read from: '$($got.Description)', wrote '$desc'"
            $twice = $false; try { & $real.TaskCreate $tn (Join-Path $env:SystemRoot 'System32\hostname.exe') 'second' } catch { $twice = $true }
            Assert-That $twice 'real TaskCreate seam REPLACED an existing task: a lost race must fail, not steal the lock'
            # A runner with no interactive session may refuse to START an Interactive task: Task
            # Scheduler saying no (a CimException) is its answer; anything else is a broken seam.
            try { & $real.TaskRun $tn } catch [Microsoft.Management.Infrastructure.CimException] { Write-Host "  note: Task Scheduler refused to start the selftest task ($($_.Exception.Message))" }
            Assert-That ((& $real.TaskResult $tn) -is [long]) 'real TaskResult seam did not return a number'
            & $real.TaskRemove $tn
            Assert-That ($null -eq (& $real.TaskGet $tn)) 'real TaskRemove seam left the task registered'
            Assert-That ([bool](Get-ScheduledTask -TaskName $tn -TaskPath $folder -ErrorAction SilentlyContinue)) "real TaskRemove seam removed the task of the same name in ANOTHER folder ($folder)"
        } catch { $fails.Add("a real task seam threw: $($_.Exception.Message)") }
        finally {
            # Every folder: this is the cleanup, and the planted task is in one of its own.
            try { Unregister-ScheduledTask -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue } catch { }
            try { $svc = New-Object -ComObject Schedule.Service; $svc.Connect(); $svc.GetFolder('\').DeleteFolder($tn + '-elsewhere', 0) } catch { }
        }
    } finally { if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp } }

    if ($fails.Count) { $fails | ForEach-Object { Write-Host "  SELFTEST FAIL: $_" }; Write-Host "docker-desktop-start: selftest FAILED ($($fails.Count))"; exit 1 }
    Write-Host 'docker-desktop-start: selftest OK'
    exit 0
}

$result = Invoke-DockerDesktopStart -S (Get-RealSeams -ProbeSec $ProbeSec) -TimeoutSec $TimeoutSec -PollSec $PollSec -ProbeSec $ProbeSec -DockerExe $DockerExe -TaskName $TaskName -BackendError $BackendError
if ($result.Rc -ne 0) { [Console]::Error.WriteLine("docker-desktop-start: FAILED ($($result.Result)) -- $($result.Reason)") }
foreach ($line in $result.Lines) { if ($result.Rc -eq 0) { Write-Output $line } else { [Console]::Error.WriteLine($line) } }
$null = Write-RunLog -Path $LogFile -R $result
exit $result.Rc
