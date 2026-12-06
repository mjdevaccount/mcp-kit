# sync-lockedpython-selftest.ps1 -- _pyshim.ps1's Sync-LockedPython (a register script's venv guard) against
# a FAKE uv, so every verdict is proven without a real venv or the network, on Linux pwsh (CI) and
# Windows PowerShell 5.1 alike. pyshim-selftest.ps1 cannot carry these: it needs a Windows venv,
# so this one also runs on Linux.
# Cases: in step -> no reason; behind the lock (--check rc 1) -> a reason naming it; a failed sync
# -> a reason; a sync that changed packages -> still a pass; a hung uv -> killed and named; no uv
# -> a reason, never a pass. Exit 0 ok, 1 a case failed, 2 could not run.
$ErrorActionPreference = 'Stop'
# Native calls go through Invoke-Native (_native.ps1; native-call-lint holds it).
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
. (Join-Path $PSScriptRoot '_pyshim.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('sync-lockedpython-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$fails = @()
function Want([string]$Name, $Got, $Exp) { if ("$Got" -ne "$Exp") { $script:fails += "$Name -- got '$Got', want '$Exp'" } }
try {
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    $onWindows = $env:OS -eq 'Windows_NT'
    if ($onWindows) {
        $fakeUv = Join-Path $tmp 'uv.cmd'
        [IO.File]::WriteAllText($fakeUv, "@echo off`r`nif defined FAKE_UV_OUT echo %FAKE_UV_OUT%`r`nif defined FAKE_UV_SLEEP ping -n %FAKE_UV_SLEEP% 127.0.0.1 >nul`r`nexit /b %FAKE_UV_RC%`r`n")
    } else {
        $fakeUv = Join-Path $tmp 'uv'
        [IO.File]::WriteAllText($fakeUv, "#!/bin/sh`n[ -n `"`$FAKE_UV_OUT`" ] && echo `"`$FAKE_UV_OUT`"`n[ -n `"`$FAKE_UV_SLEEP`" ] && sleep `"`$FAKE_UV_SLEEP`"`nexit `"`${FAKE_UV_RC:-0}`"`n")
        $c = Invoke-Native { chmod +x $fakeUv }
        if ($c.Rc -ne 0) { Write-Output "sync-lockedpython-selftest: COULD NOT RUN -- chmod +x $fakeUv failed"; exit 2 }
    }
    $sync = { param([hashtable]$E, [switch]$Check, [int]$T = 30)
        foreach ($k in $E.Keys) { Set-Item "Env:$k" $E[$k] }
        try { Sync-LockedPython -CheckOnly:$Check -Uv $fakeUv -Project $tmp -TimeoutSeconds $T 6>$null }
        finally { foreach ($k in 'FAKE_UV_RC', 'FAKE_UV_OUT', 'FAKE_UV_SLEEP') { Remove-Item "Env:$k" -ErrorAction SilentlyContinue } } }

    Want 'in step -> no reason' (& $sync @{ FAKE_UV_RC = '0' }) ''
    Want 'behind the lock (--check rc 1) -> a reason naming it' ([bool]((& $sync @{ FAKE_UV_RC = '1'; FAKE_UV_OUT = 'error: The environment is outdated' } -Check) -match 'is not its uv.lock.*outdated')) $true
    Want 'a failed sync -> a reason' ([bool]((& $sync @{ FAKE_UV_RC = '2'; FAKE_UV_OUT = 'error: boom' }) -match 'uv sync --locked failed, rc 2')) $true
    Want 'a sync that changed packages -> still a pass' (& $sync @{ FAKE_UV_RC = '0'; FAKE_UV_OUT = ' + packaging==24.2' }) ''
    Want 'a hung uv -> killed and named' ([bool]((& $sync @{ FAKE_UV_RC = '0'; FAKE_UV_SLEEP = '8' } -T 2) -match 'did not finish in 2s')) $true
    Want 'no uv -> a reason, never a pass' ([bool]((Sync-LockedPython -Uv (Join-Path $tmp 'absent') -Project $tmp) -match 'no uv')) $true
} catch {
    $fails += "selftest crashed: $($_.Exception.Message)"
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($fails) { $fails | ForEach-Object { Write-Output "  SELFTEST FAIL: $_" }; Write-Output 'sync-lockedpython-selftest: FAILED'; exit 1 }
Write-Output 'sync-lockedpython-selftest: OK (in step passes; behind-the-lock, a failed sync, a hung uv and no uv each give a reason; a changing sync still passes)'
exit 0
