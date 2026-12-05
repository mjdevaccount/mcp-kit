<#
.SYNOPSIS
  Point Gateway/bin/live/current.txt at a new build: whole-file swap, retried, never a stray .tmp.

.DESCRIPTION
  Every open session's gateway front polls current.txt (README "Self-refresh"), so register.ps1
  never writes it in place -- a reader could see it empty or half-written. It writes current.txt.tmp
  and swaps it in: File.Move on a first registration, File.Replace after.

  File.Replace REFUSES while any reader holds current.txt open without delete-sharing (a front
  mid-read, an editor, a virus scanner; Windows PowerShell 5.1 surfaces it as an IOException).
  register.ps1 used to call it once: one unlucky poll failed the whole registration AFTER the build
  and the smoke passed, with current.txt.tmp left behind (review 2026-11-14, item 6). So:
    * the swap is RETRIED (-Attempts, -DelayMs apart; a front's read lasts microseconds);
    * a pointer still held after the last attempt fails with a message that says so, and the
      pointer is left exactly as it was (it names the previous build, which keeps serving);
    * current.txt.tmp is removed on EVERY exit, success or failure.
  Extracted from register.ps1 so it runs under -SelfTest against a temp directory: no User scope,
  no Claude config, no real Gateway/bin/live.

  Usage:
    gateway-pointer-write.ps1 -Pointer <path to current.txt> -Dll <path to Mcp.Gateway.dll>
    gateway-pointer-write.ps1 -SelfTest
  Exit: 0 = pointer names -Dll; 1 = it could not be swapped (the old pointer is untouched);
        2 = bad arguments.
#>
[CmdletBinding()]
param(
    [string]$Pointer,
    [string]$Dll,
    [int]$Attempts = 20,
    [int]$DelayMs = 250,
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'

# Swap $Text into $Path whole. $OnRetry (tests only) runs before each RETRY with the attempt number.
# Returns the number of attempts it took; throws when the last one failed. The .tmp never survives.
function Write-GatewayPointer {
    param([string]$Path, [string]$Text, [int]$Attempts, [int]$DelayMs, [scriptblock]$OnRetry)
    $tmp = $Path + '.tmp'
    $last = $null
    try {
        for ($i = 1; $i -le $Attempts; $i++) {
            if ($i -gt 1) {
                if ($OnRetry) { & $OnRetry $i }
                Start-Sleep -Milliseconds $DelayMs
            }
            try {
                [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding $false))
                # [NullString]::Value, not $null: PS 5.1 passes $null as '' and Replace throws "not of a legal form".
                if (Test-Path -LiteralPath $Path) { [System.IO.File]::Replace($tmp, $Path, [NullString]::Value) }
                else { [System.IO.File]::Move($tmp, $Path) }
                return $i
            } catch [System.IO.IOException], [System.UnauthorizedAccessException] {
                $last = $_.Exception
            }
        }
        throw ("current.txt could not be swapped after $Attempts attempt(s) over ~" + [int]($Attempts * $DelayMs / 1000) +
            "s: something holds $Path open without delete-sharing (" + $last.GetType().Name + ': ' + $last.Message.Trim() +
            '). It was NOT changed: open sessions keep the build it names. Close what holds it and re-run register.ps1.')
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

if ($SelfTest) {
    $fails = 0; $cases = 0
    function Check($name, $got, $want) {
        $script:cases++
        if ($got -ne $want) { $script:fails++; Write-Output "  SELFTEST FAIL: $name -> $got (expected $want)" }
    }
    $tmpRoot = Join-Path ([IO.Path]::GetTempPath()) ('gw-pointer-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $held = $null
    try {
        New-Item -ItemType Directory -Force $tmpRoot | Out-Null
        $p = Join-Path $tmpRoot 'current.txt'
        $read = { [IO.File]::ReadAllText($p) }
        $noTmp = { -not (Test-Path -LiteralPath ($p + '.tmp')) }

        $n = Write-GatewayPointer -Path $p -Text "A`n" -Attempts 3 -DelayMs 10
        Check 'first registration (no pointer yet): it is created' "$n|$(& $read)" "1|A`n"
        Check 'first registration leaves no .tmp' (& $noTmp) $true

        $n = Write-GatewayPointer -Path $p -Text "B`n" -Attempts 3 -DelayMs 10
        Check 'replace: the pointer names the new build' "$n|$(& $read)" "1|B`n"
        Check 'replace leaves no .tmp' (& $noTmp) $true

        # A reader that holds it the way a plain open does: read-sharing only, NO delete-sharing.
        $held = [IO.File]::Open($p, 'Open', 'Read', 'Read')
        $err = $null
        try { Write-GatewayPointer -Path $p -Text "C`n" -Attempts 3 -DelayMs 10 | Out-Null } catch { $err = $_.Exception.Message }
        Check 'a reader holding it for every attempt: a clear failure, not a raw exception' ([bool]($err -match 'could not be swapped after 3 attempt')) $true
        Check 'the failure says the old pointer is untouched' ([bool]($err -match 'NOT changed')) $true
        $held.Dispose(); $held = $null
        Check 'after that failure the pointer still names the previous build' (& $read) "B`n"
        Check 'after that failure no .tmp is left behind' (& $noTmp) $true

        # Held, then released between attempts: the retry is what lands it.
        $held = [IO.File]::Open($p, 'Open', 'Read', 'Read')
        $release = { param($i) if ($i -eq 2 -and $script:held) { $script:held.Dispose(); $script:held = $null } }
        $n = Write-GatewayPointer -Path $p -Text "D`n" -Attempts 5 -DelayMs 10 -OnRetry $release
        Check 'a reader that lets go mid-retry: the swap lands on the retry' "$n|$(& $read)" "2|D`n"
        Check 'a landed retry leaves no .tmp' (& $noTmp) $true

        # A .tmp left by a run that died before this one is simply overwritten.
        [IO.File]::WriteAllText($p + '.tmp', 'stale')
        Write-GatewayPointer -Path $p -Text "E`n" -Attempts 2 -DelayMs 10 | Out-Null
        Check 'a stale .tmp from a dead run does not block or leak into the pointer' "$(& $read)|$(& $noTmp)" "E`n|True"

        # The script's own entry point, as register.ps1 calls it: exit codes and the file.
        $held = [IO.File]::Open($p, 'Open', 'Read', 'Read')
        & $PSCommandPath -Pointer $p -Dll 'C:\x\F\Mcp.Gateway.dll' -Attempts 2 -DelayMs 10 | Out-Null
        $rc = $LASTEXITCODE
        $held.Dispose(); $held = $null
        Check 'entry point, pointer held throughout: exit 1, pointer unchanged, no .tmp' "$rc|$(& $read)|$(& $noTmp)" "1|E`n|True"
        & $PSCommandPath -Pointer $p -Dll 'C:\x\F\Mcp.Gateway.dll' -Attempts 2 -DelayMs 10 | Out-Null
        Check 'entry point, free: exit 0 and the pointer names the DLL' "$LASTEXITCODE|$(& $read)" "0|C:\x\F\Mcp.Gateway.dll`n"
        & $PSCommandPath -Pointer $p | Out-Null
        Check 'entry point without -Dll: exit 2' $LASTEXITCODE 2
    } finally {
        if ($held) { $held.Dispose() }
        Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($fails) { Write-Output "gateway-pointer-write: selftest FAILED ($fails of $cases)"; exit 1 }
    Write-Output "gateway-pointer-write: selftest OK ($cases cases)"
    exit 0
}

if (-not $Pointer -or -not $Dll) { Write-Output 'gateway-pointer-write: -Pointer and -Dll are required'; exit 2 }
try {
    $n = Write-GatewayPointer -Path $Pointer -Text ($Dll + "`n") -Attempts $Attempts -DelayMs $DelayMs
    if ($n -gt 1) { Write-Output "gateway-pointer-write: current.txt was held; swapped on attempt $n" }
    exit 0
} catch {
    Write-Output ('gateway-pointer-write: ' + $_.Exception.Message)
    exit 1
}
