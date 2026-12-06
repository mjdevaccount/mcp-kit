# hookform-selftest.ps1 -- prove scripts/_hookform.ps1 on REAL processes, both directions.
#
# A consumer's hook registrar writes every settings.json hook in EXEC form (command + args, spawned with no
# shell) from the one `$...Cmd` string that defines it. A wrong split is a hook that never runs and,
# because hooks fail OPEN, looks exactly like one with nothing to say. So:
#   1. the split: a quoted interpreter path with a space, the script, trailing args; timeout only
#      when asked;
#   2. the entry survives the registrar's own JSON round trip (PS 5.1 unrolls a one-element array
#      to a scalar in some paths; a scalar `args` is a different hook to Claude Code);
#   3. Format-Hook reads a live entry: exec after the round trip equals the fresh want, and the SAME
#      command left in shell form does NOT (an install from before exec form must read as drift);
#   4. the entry RUNS: spawned directly from command + args (no shell, as Claude Code does), a
#      script under a path with a space gets its argv, reads stdin, and its exit 2 (BLOCK) passes
#      through. Its positive assertions cannot pass unless the split script actually ran.
# Exit 0 = all pass, 1 = a case failed, 2 = could not run (no python on PATH).
$ErrorActionPreference = 'Stop'
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
. (Join-Path $PSScriptRoot '_hookform.ps1')

$fails = New-Object System.Collections.Generic.List[string]
function Assert-Case([bool]$ok, [string]$why) { if (-not $ok) { $fails.Add($why) } }

# 1. the split
$py = 'C:\Program Files\x y\.venv\Scripts\python.exe'
$h = ConvertTo-ExecHook "`"$py`" `"C:\r\mcp\scripts\session_handoff.py`" --brief"
Assert-Case ($h.command -eq $py) "command is the unquoted interpreter path, got '$($h.command)'"
Assert-Case ((@($h.args) -join '|') -eq 'C:\r\mcp\scripts\session_handoff.py|--brief') "args are script + flag, got '$(@($h.args) -join '|')'"
Assert-Case ($h.PSObject.Properties.Name -notcontains 'timeout') "no timeout unless asked"
$t = ConvertTo-ExecHook "python `"C:\r\mcp\hooks\parent_router.py`"" -Timeout 60
Assert-Case ($t.command -eq 'python' -and $t.timeout -eq 60 -and @($t.args).Count -eq 1) "a bare `python` hook with a timeout splits to python + one arg + 60"

# 2. the registrar's JSON round trip (Write-Settings: ConvertTo-Json -Depth 12)
$doc = [pscustomobject]@{ hooks = [pscustomobject]@{ UserPromptSubmit = @([pscustomobject]@{ hooks = @($t) }) } }
$back = ($doc | ConvertTo-Json -Depth 12 | ConvertFrom-Json).hooks.UserPromptSubmit[0].hooks[0]
Assert-Case ($back.args -is [array] -and @($back.args).Count -eq 1) "a one-arg entry keeps args an ARRAY through the JSON round trip"

# 3. reading a live entry
Assert-Case ((Format-Hook $back) -eq (Format-Hook $t)) "a round-tripped exec entry reads equal to the fresh want"
$shell = [pscustomobject]@{ type = 'command'; command = "python `"C:\r\mcp\hooks\parent_router.py`"" }
Assert-Case ((Format-Hook $shell) -ne (Format-Hook $t)) "the same command in SHELL form reads as drift, not current"
# UNQUOTED: the form itself, not a stray quote, must tell them apart (reviewer 1058 F2: with the
# exec/shell prefix removed the quoted case above still passed).
$bare = [pscustomobject]@{ type = 'command'; command = 'python C:\r\mcp\hooks\parent_router.py' }
Assert-Case ((Format-Hook $bare) -ne (Format-Hook $t)) "an UNQUOTED shell-form command reads as drift, not current"
Assert-Case ((Format-Hook $shell) -like '*parent_router.py*' -and (Format-Hook $t) -like '*parent_router.py*') "both forms are FOUND by script name (detection and purge)"

# 4. the entry runs
$pyExe = Get-Command python -ErrorAction SilentlyContinue
if (-not $pyExe) { Write-Output "hookform-selftest: COULD NOT RUN -- no python on PATH"; exit 2 }
$dir = Join-Path ([IO.Path]::GetTempPath()) "hookform selftest $PID"
New-Item -ItemType Directory -Force $dir | Out-Null
try {
    $script = Join-Path $dir 'hook.py'
    # utf-8-sig: a hosted runner's 5.1 still prefixed the pipe with a BOM under the $OutputEncoding
    # below (mcp-kit#4's first run); the case is that stdin ARRIVES, not how this harness encodes it
    [IO.File]::WriteAllText($script, "import sys`nd = sys.stdin.buffer.read().decode('utf-8-sig')`nprint('ARGV=' + '|'.join(sys.argv[1:]) + ' STDIN=' + d.strip())`nsys.exit(2)`n")
    $e = ConvertTo-ExecHook "python `"$script`" --brief"
    # PS 5.1 pipes native stdin with a BOM by default; Claude Code sends the hook JSON without one.
    $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $r = Invoke-Native { '{"x":1}' | & $e.command @($e.args) }
    $out = @($r.All | ForEach-Object { "$_" })
    $rc = $r.Rc
    Assert-Case ($rc -eq 2) "the exec entry's exit 2 (BLOCK) passes through, got $rc"
    Assert-Case (($out -join "`n") -match 'ARGV=--brief STDIN=\{"x":1\}') "the exec entry runs the script with its argv and stdin, got '$($out -join ' / ')'"
} finally {
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
}

foreach ($f in $fails) { Write-Output "  SELFTEST FAIL: $f" }
if ($fails.Count) { Write-Output "hookform-selftest: FAILED ($($fails.Count))"; exit 1 }
Write-Output "hookform-selftest: OK (exec split, JSON round trip keeps args an array, shell form quoted or not reads as drift, the entry runs with argv/stdin/exit 2)"
exit 0
