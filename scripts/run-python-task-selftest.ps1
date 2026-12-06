# run-python-task-selftest.ps1 -- the shared Python-task payload, proven both ways on REAL files.
#
# Builds a scratch KIT (a git repo holding copies of run-python-task.ps1 and the helpers it loads)
# and a scratch CONSUMER (a probe script beside a real `python -m venv`), then runs the payload as
# a task would, `powershell.exe -File run-python-task.ps1 ...`, and checks:
#   - at the pin: the probe runs, its arguments arrive verbatim (a space included), its exit code
#     passes through unchanged (3 stays 3);
#   - no -PinFile: it runs (no pin, no check -- the registrar says so);
#   - a kit OFF its pin, a pin file with no sha, a missing script, a missing venv: exit 2 naming
#     what went unchecked, and the probe NEVER ran (it writes a marker when it does);
#   - Get-GitHead (_githead.ps1) reads a detached HEAD, a branch's loose ref, a PACKED ref, and a
#     WORKTREE's HEAD through its gitdir file -- each the sha `git rev-parse` gives -- and $null for
#     a directory that is not a checkout.
# Exit 0 ok, 1 a case failed, 2 could not run (no python or git to build the scratch with).
$ErrorActionPreference = 'Stop'
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
. (Join-Path $PSScriptRoot '_githead.ps1')

$sys = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
if (-not $sys) { Write-Output 'run-python-task-selftest: COULD NOT RUN -- no python.exe on PATH'; exit 2 }
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Output 'run-python-task-selftest: COULD NOT RUN -- no git on PATH'; exit 2 }
$ps = (Get-Process -Id $PID).Path
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('rpt-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$fails = @()
function Want([string]$Name, $Got, $Exp) { if ("$Got" -ne "$Exp") { $script:fails += "$Name -- got '$Got', want '$Exp'" } }
function G([string]$Dir) {
    $a = $args
    $r = Invoke-Native { & git -C $Dir -c user.name=t -c user.email=t@t -c commit.gpgsign=false @a }
    if ($r.Rc -ne 0) { throw "git $($a -join ' ') exited $($r.Rc): $($r.Err -join ' ')" }
    ($r.Out -join "`n")
}
try {
    # -- the scratch kit: a git repo whose scripts\ holds the payload and what it dot-sources ----
    $kit = Join-Path $tmp 'kit'
    New-Item -ItemType Directory -Force (Join-Path $kit 'scripts') | Out-Null
    foreach ($f in 'run-python-task.ps1', '_githead.ps1', '_pyshim.ps1') { Copy-Item (Join-Path $PSScriptRoot $f) (Join-Path $kit 'scripts') }
    $null = G $kit init -q
    $null = G $kit add -A
    $null = G $kit commit -q -m one
    $sha1 = "$(G $kit rev-parse HEAD)".Trim()
    $null = G $kit commit -q --allow-empty -m two
    $sha2 = "$(G $kit rev-parse HEAD)".Trim()
    $null = G $kit checkout -q --detach $sha1      # a pinned checkout sits detached at its pin
    $payload = Join-Path $kit 'scripts\run-python-task.ps1'

    # -- the scratch consumer: a probe beside a real venv ----------------------------------------
    $c = Join-Path $tmp 'c'
    New-Item -ItemType Directory -Force $c | Out-Null
    $v = Join-Path $c '.venv'
    $null = Invoke-Native { & $sys -m venv --without-pip $v }
    if (-not (Test-Path (Join-Path $c '.venv\Scripts\python.exe'))) { Write-Output 'run-python-task-selftest: COULD NOT RUN -- the venv was not built'; exit 2 }
    $probe = Join-Path $c 'probe.py'
    $ran = Join-Path $tmp 'ran.txt'
    [IO.File]::WriteAllText($probe, @"
import json, sys
open(r'$ran', 'w').write(json.dumps(sys.argv[1:]))
sys.exit(int(sys.argv[1]) if len(sys.argv) > 1 and sys.argv[1].isdigit() else 0)
"@)
    $pinAt = Join-Path $tmp 'pin-at.ref';  [IO.File]::WriteAllText($pinAt, "v9.9.9 $sha1`n")
    $pinOff = Join-Path $tmp 'pin-off.ref'; [IO.File]::WriteAllText($pinOff, "v9.9.9 $sha2`n")
    $pinBad = Join-Path $tmp 'pin-bad.ref'; [IO.File]::WriteAllText($pinBad, "v9.9.9 not-a-sha`n")

    # A task's run: a fresh powershell.exe -File, as run-hidden.vbs starts it.
    function Run([string[]]$A) {
        Remove-Item -LiteralPath $ran -Force -ErrorAction SilentlyContinue
        $o = Invoke-Native { & $ps -NoProfile -ExecutionPolicy Bypass -File $payload @A }
        [pscustomobject]@{ rc = $o.Rc; out = ($o.All -join ' | '); ran = $(if (Test-Path $ran) { (Get-Content -Raw $ran | ConvertFrom-Json) -join '|' } else { $null }) }
    }
    $u = 'probe UNCHECKED, not clean'

    $r = Run @('-Script', $probe, '-Unchecked', $u, '-PinFile', $pinAt, '3', 'a b', '--act')
    Want 'at the pin: the exit code passes through unchanged' $r.rc 3
    Want 'at the pin: the arguments arrive verbatim' $r.ran '3|a b|--act'

    $r = Run @('-Script', $probe, '-Unchecked', $u, '0')
    Want 'no -PinFile: it runs' "$($r.rc) $($r.ran)" '0 0'

    $r = Run @('-Script', $probe, '-Unchecked', $u, '-PinFile', $pinOff, '0')
    Want 'off the pin: exit 2' $r.rc 2
    Want 'off the pin: the probe never ran' $r.ran $null
    Want 'off the pin: it names both shas and what went unchecked' ([bool]($r.out -match [regex]::Escape($sha1) -and $r.out -match [regex]::Escape($sha2) -and $r.out -match 'UNCHECKED')) $true

    $r = Run @('-Script', $probe, '-Unchecked', $u, '-PinFile', $pinBad, '0')
    Want 'a pin file with no sha: exit 2, nothing ran' "$($r.rc) $($r.ran)" '2 '

    $r = Run @('-Script', (Join-Path $c 'gone.py'), '-Unchecked', $u, '0')
    Want 'a missing script: exit 2 naming what went unchecked' "$($r.rc) $([bool]($r.out -match 'UNCHECKED'))" '2 True'

    $r = Run @('-Script', $probe, '-Unchecked', $u, '-Project', $tmp, '0')
    Want 'a missing venv: exit 2, nothing ran' "$($r.rc) $($r.ran)" '2 '

    # -- Get-GitHead against git's own answer, every layout a pinned kit can be in --------------
    Want 'a detached HEAD' (Get-GitHead $kit) $sha1
    $null = G $kit checkout -q -B main $sha2
    Want 'a branch (loose ref)' (Get-GitHead $kit) $sha2
    $null = G $kit pack-refs --all
    Want 'a branch (packed ref)' (Get-GitHead $kit) $sha2
    $wt = Join-Path $tmp 'wt'
    $null = G $kit worktree add -q --detach $wt $sha1
    Want 'a worktree (gitdir file), detached' (Get-GitHead $wt) $sha1
    $null = G $wt checkout -q -b side
    Want 'a worktree on a branch (ref in the common dir)' (Get-GitHead $wt) $sha1
    Want 'not a checkout: $null' ($null -eq (Get-GitHead $c)) $true
} catch {
    $fails += "selftest crashed: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fails) { $fails | ForEach-Object { Write-Output "  SELFTEST FAIL: $_" }; Write-Output 'run-python-task-selftest: FAILED'; exit 1 }
Write-Output 'run-python-task-selftest: OK (at the pin it runs with argv and exit passed through; off the pin, no sha, no script, no venv = exit 2 and nothing ran; Get-GitHead matches git on detached, loose, packed and worktree HEADs)'
exit 0
