# pyshim-selftest.ps1 -- _pyshim.ps1's one-process venv run, proven on a REAL venv both ways.
#
# Builds a throwaway venv (`python -m venv --without-pip`; its python.exe is CPython's launcher)
# and checks, against the processes and the interpreter it actually gets:
#   - Invoke-LockedPython runs ONE process (the interpreter's parent is this PowerShell, not the
#     launcher), as the venv (sys.executable, sys.prefix), with argv and the exit code passed
#     through, and leaves __PYVENV_LAUNCHER__ as it found it (unset, or a caller's own value);
#   - Test-LockedPythonBypass agrees on that venv and clears a stale marker; when the venv is NOT
#     honoured (PYTHONEXECUTABLE outranks the variable, so the base runs as itself) it reports why and writes the marker;
#   - with the marker, Invoke-LockedPython goes back through the launcher (two processes, still the venv).
# Exit 0 ok, 1 a case failed, 2 could not run (no python, or the venv could not be built).
$ErrorActionPreference = 'Stop'
# Native calls go through Invoke-Native (scripts/_native.ps1; native-call-lint holds it).
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
. (Join-Path $PSScriptRoot '_pyshim.ps1')

$sys = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
if (-not $sys) { Write-Output 'pyshim-selftest: COULD NOT RUN -- no python.exe on PATH to build a venv from'; exit 2 }
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('pyshim-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$fails = @()
function Want([string]$Name, $Got, $Exp) { if ("$Got" -ne "$Exp") { $script:fails += "$Name -- got '$Got', want '$Exp'" } }
try {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $venv = Join-Path $tmp 'v'
    $null = Invoke-Native { & $sys -m venv --without-pip $venv }
    $py = Join-Path $venv 'Scripts\python.exe'
    if (-not (Test-Path -LiteralPath $py)) { Write-Output "pyshim-selftest: COULD NOT RUN -- $sys -m venv built no $py"; exit 2 }
    $probe = Join-Path $tmp 'probe.py'
    [IO.File]::WriteAllText($probe, @'
import json, os, sys
print(json.dumps({"exe": sys.executable, "prefix": sys.prefix, "ppid": os.getppid(),
                  "env": os.environ.get("__PYVENV_LAUNCHER__"), "argv": sys.argv[1:]}))
sys.exit(int(os.environ.get("PROBE_RC", "0")))
'@)
    $run = { param([string[]]$A) $o = Invoke-LockedPython $py $probe @A; [pscustomobject]@{ j = (@($o)[-1] | ConvertFrom-Json); rc = $LASTEXITCODE } }

    Want 'the base interpreter is pyvenv.cfg home\python.exe' ([bool](Get-LockedBasePython $py)) $true

    # typed into the call, as every shim does (a splatted array is not the shims' form)
    $o = Invoke-LockedPython $py $probe --act 'a b' -x --days 30
    Want 'argv typed into the call passes through verbatim' ((@($o)[-1] | ConvertFrom-Json).argv -join '|') '--act|a b|-x|--days|30'
    Want 'a bare python (not a venv path) is not handed a base' ([bool](Get-LockedBasePython 'python')) $false
    $r = & $run @('--act', 'a b', '-x')
    Want 'one process: the interpreter''s parent is this PowerShell' $r.j.ppid $PID
    Want 'it runs AS the venv: sys.executable' $r.j.exe ([IO.Path]::GetFullPath($py))
    Want 'it runs AS the venv: sys.prefix' $r.j.prefix ([IO.Path]::GetFullPath($venv))
    Want 'argv passes through verbatim' ($r.j.argv -join '|') '--act|a b|-x'
    Want 'exit 0 passes through' $r.rc 0
    Want '__PYVENV_LAUNCHER__ is not left set' (Test-Path Env:__PYVENV_LAUNCHER__) $false
    $env:PROBE_RC = '3'
    $r = & $run @()
    Remove-Item Env:PROBE_RC
    Want 'a nonzero exit passes through' $r.rc 3
    $env:__PYVENV_LAUNCHER__ = 'callers-own'
    $null = & $run @()
    Want 'a caller''s own __PYVENV_LAUNCHER__ is restored' $env:__PYVENV_LAUNCHER__ 'callers-own'
    Remove-Item Env:__PYVENV_LAUNCHER__

    $marker = Join-Path $venv 'launcher-only'
    [IO.File]::WriteAllText($marker, 'stale')
    Want 'the probe agrees on a real venv' (Test-LockedPythonBypass $py) ''
    Want 'an agreeing probe clears a stale marker' (Test-Path -LiteralPath $marker) $false

    $env:PYTHONEXECUTABLE = Get-LockedBasePython $py   # outranks __PYVENV_LAUNCHER__: the variable is ignored, as a future CPython might
    $why = Test-LockedPythonBypass $py
    Remove-Item Env:PYTHONEXECUTABLE
    Want 'a venv that is not honoured -> the probe says why' ([bool]($why -match 'not this venv')) $true
    Want 'a venv that is not honoured -> the marker is written' (Test-Path -LiteralPath $marker) $true
    Want 'the marker -> no base interpreter is handed out' ([bool](Get-LockedBasePython $py)) $false
    $r = & $run @()
    Want 'the marker -> back through the launcher (parent is not this PowerShell)' ($r.j.ppid -ne $PID) $true
    Want 'the marker -> still the venv' $r.j.prefix ([IO.Path]::GetFullPath($venv))
    Want 'the probe agrees again -> the marker is cleared' "$(Test-LockedPythonBypass $py) $(Test-Path -LiteralPath $marker)" ' False'
    $r = & $run @()
    Want 'and the next call is one process again' $r.j.ppid $PID
} catch {
    $fails += "selftest crashed: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fails) { $fails | ForEach-Object { Write-Output "  SELFTEST FAIL: $_" }; Write-Output 'pyshim-selftest: FAILED'; exit 1 }
Write-Output 'pyshim-selftest: OK (one process as the venv, argv/exit/env pass through; the probe agrees on a real venv, catches one that is not honoured and fails closed to the launcher, and reopens when it agrees again)'
exit 0
