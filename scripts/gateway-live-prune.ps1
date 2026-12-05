<#
.SYNOPSIS
  Prune old Gateway/bin/live/<build> directories, never one a live gateway may still load.

.DESCRIPTION
  register.ps1 keeps the newest builds and deletes the rest. Before the self-refreshing front
  (2026-11-14) "a running session holds it locked, so Remove-Item fails and it stays" was the
  whole safety rule. It is not enough any more, and it was never quite true:
    * Remove-Item -Recurse deletes every file that is NOT open -- FRONT-VERSION.txt, a deps.json,
      an assembly not loaded yet -- and leaves a half-directory that can no longer start.
    * A front RESPAWNS its child from a DLL path (child_dll), may fall BACK to the previous build
      (fallback_dll, during probation), and keeps a draining child alive (draining_dlls). None of
      those is necessarily open at the moment this runs.
  So a directory is pinned when ANY of these names it: a live front's state file (child_dll,
  front_dll, fallback_dll, draining_dlls; "live" = the pid runs AND started when the file says),
  or the command line of any running Mcp.Gateway.dll process. A state file that does not parse
  makes the pin set UNKNOWN, and an unknown pin set prunes NOTHING (unknown is never zero).

  Usage:
    gateway-live-prune.ps1 -LiveRoot <dir> -Keep <dir> [-StateDir <dir>] [-KeepNewest 2] [-DryRun]
    gateway-live-prune.ps1 -SelfTest
  Exit: 0 = done (or nothing to do), 2 = could not decide (nothing deleted).
#>
[CmdletBinding()]
param(
    [string]$LiveRoot,
    [string]$Keep,
    [string]$StateDir = (Join-Path $env:USERPROFILE '.claude\gateway-fronts'),
    [int]$KeepNewest = 2,
    [switch]$DryRun,
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'

$script:Norm = { param($s) ($s -replace '/', '\').Trim().TrimEnd('\').ToLowerInvariant() }

# PURE: which build directories under $Root are pinned. $States are parsed state objects;
# $Alive answers "is pid N running and did it start at T" (injected, so the selftest is offline);
# $CommandLines are the command lines of running Mcp.Gateway.dll processes.
function Get-PinnedBuildDirs {
    param([string]$Root, [object[]]$States, [scriptblock]$Alive, [string[]]$CommandLines)
    $root = & $script:Norm $Root
    $pins = @{}
    $add = {
        param($dll)
        if ([string]::IsNullOrWhiteSpace([string]$dll)) { return }
        $d = & $script:Norm (Split-Path -Parent ([string]$dll))
        if ($d.StartsWith($root + '\')) { $pins[$d] = $true }
    }
    foreach ($st in @($States | Where-Object { $_ })) {
        if (-not (& $Alive ([int]$st.front_pid) $st.front_started)) { continue }
        & $add $st.child_dll
        & $add $st.front_dll
        & $add $st.fallback_dll
        foreach ($x in @($st.draining_dlls | Where-Object { $_ })) { & $add $x }
    }
    foreach ($cl in @($CommandLines | Where-Object { $_ })) {
        $m = [regex]::Match([string]$cl, '([A-Za-z]:[^" ]*?Mcp\.Gateway\.dll)')
        if ($m.Success) { & $add $m.Groups[1].Value }
    }
    @($pins.Keys)
}

# PURE: which directories to delete, newest-first ordering decided by the caller's LastWriteTime.
function Select-PruneDirs {
    param([object[]]$Dirs, [string]$Keep, [string[]]$Pinned, [int]$KeepNewest)
    $keepN = & $script:Norm $Keep
    $pin = @{}; foreach ($p in $Pinned) { $pin[(& $script:Norm $p)] = $true }
    @($Dirs | Where-Object { (& $script:Norm $_.FullName) -ne $keepN } |
        Sort-Object LastWriteTime -Descending | Select-Object -Skip $KeepNewest |
        Where-Object { -not $pin.ContainsKey((& $script:Norm $_.FullName)) })
}

function Test-LiveFront {
    param([int]$FrontPid, $Started)
    try {
        $p = Get-Process -Id $FrontPid -ErrorAction Stop
        if ($null -eq $Started) { return $true }   # cannot tell: treat as live (keeps more)
        $t = ([datetime]$Started).ToUniversalTime()
        return [math]::Abs(($p.StartTime.ToUniversalTime() - $t).TotalSeconds) -le 2
    } catch [Microsoft.PowerShell.Commands.ProcessCommandException] { return $false }
    catch { return $true }   # access denied etc.: not ours to judge, so keep its builds
}

if ($SelfTest) {
    $fails = 0; $cases = 0
    function Check($name, $got, $want) {
        $script:cases++
        if ($got -ne $want) { $script:fails++; Write-Output "  SELFTEST FAIL: $name -> $got (expected $want)" }
    }
    $R = 'C:\x\Gateway\bin\live'
    $T = [datetime]'2026-11-14T12:00:00Z'
    $alive = { param($pid_, $started) $pid_ -in 10, 20 }
    $st = @(
        [pscustomobject]@{ front_pid = 10; front_started = $T; child_dll = "$R/cccc/Mcp.Gateway.dll"; front_dll = "$R\ffff\Mcp.Gateway.dll"
                           fallback_dll = "$R\bbbb\Mcp.Gateway.dll"; draining_dlls = @("$R\dddd\Mcp.Gateway.dll") },
        [pscustomobject]@{ front_pid = 99; front_started = $T; child_dll = "$R\gone\Mcp.Gateway.dll"; front_dll = $null; fallback_dll = $null; draining_dlls = @() },
        [pscustomobject]@{ front_pid = 20; front_started = $T; child_dll = 'C:\elsewhere\Mcp.Gateway.dll'; front_dll = $null; fallback_dll = $null; draining_dlls = $null }
    )
    $cl = @("dotnet $R\pppp\Mcp.Gateway.dll", '"C:\Program Files\dotnet\dotnet.exe" C:/x/Gateway/bin/live/qqqq/Mcp.Gateway.dll --serve', 'notepad.exe')
    $pins = Get-PinnedBuildDirs -Root $R -States $st -Alive $alive -CommandLines $cl
    foreach ($b in 'cccc', 'ffff', 'bbbb', 'dddd', 'pppp', 'qqqq') {
        Check "a live front's or running process's build $b is pinned" ($pins -contains "c:\x\gateway\bin\live\$b") $true
    }
    Check 'a DEAD front (pid not running) pins nothing' ($pins -contains 'c:\x\gateway\bin\live\gone') $false
    Check 'a DLL outside the live root is never a pin there' (@($pins | Where-Object { $_ -like 'c:\elsewhere*' }).Count) 0

    $now = Get-Date
    $mk = { param($n, $age) [pscustomobject]@{ FullName = "$R\$n"; LastWriteTime = $now.AddHours(-$age) } }
    $dirs = @((& $mk 'new' 0), (& $mk 'n1' 1), (& $mk 'n2' 2), (& $mk 'cccc' 3), (& $mk 'old1' 4), (& $mk 'bbbb' 5), (& $mk 'old2' 6))
    $del = @(Select-PruneDirs -Dirs $dirs -Keep "$R\new" -Pinned $pins -KeepNewest 2 | ForEach-Object { Split-Path -Leaf $_.FullName })
    Check 'deletes exactly the unpinned dirs past the newest two' (($del | Sort-Object) -join ',') 'old1,old2'
    Check 'the dir being registered is never deleted' ($del -contains 'new') $false
    $none = @(Select-PruneDirs -Dirs $dirs -Keep "$R\new" -Pinned @() -KeepNewest 2 | ForEach-Object { Split-Path -Leaf $_.FullName })
    Check 'with no pins the same rule deletes the pinned ones too (the pin is what saves them)' (($none | Sort-Object) -join ',') 'bbbb,cccc,old1,old2'

    # The live path end to end, offline: a temp root, a state file naming one dir, an unparseable one.
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('gw-prune-selftest-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    try {
        $lr = Join-Path $tmp 'live'; $sd = Join-Path $tmp 'fronts'
        New-Item -ItemType Directory -Force $sd | Out-Null
        $i = 0
        foreach ($n in 'k', 'a', 'b', 'pinned', 'c') {
            $d = New-Item -ItemType Directory -Force (Join-Path $lr $n); $d.LastWriteTime = $now.AddHours(-$i); $i++
        }
        $me = Get-Process -Id $PID
        $live = [ordered]@{ front_pid = $PID; front_started = $me.StartTime.ToUniversalTime().ToString('o'); child_dll = (Join-Path $lr 'pinned\Mcp.Gateway.dll') }
        [IO.File]::WriteAllText((Join-Path $sd "$PID.json"), ($live | ConvertTo-Json))
        & $PSCommandPath -LiveRoot $lr -Keep (Join-Path $lr 'k') -StateDir $sd -KeepNewest 1 | Out-Null
        $left = @(Get-ChildItem $lr -Directory | ForEach-Object Name | Sort-Object) -join ','
        Check 'end to end: a live state file pins its child_dll dir; the rest past the newest prune' $left 'a,k,pinned'
        [IO.File]::WriteAllText((Join-Path $sd '777.json'), '{ not json')
        New-Item -ItemType Directory -Force (Join-Path $lr 'z') | ForEach-Object { $_.LastWriteTime = $now.AddDays(-9) }
        & $PSCommandPath -LiveRoot $lr -Keep (Join-Path $lr 'k') -StateDir $sd -KeepNewest 1 | Out-Null
        $rc = $LASTEXITCODE
        Check 'an unparseable state file makes the pin set UNKNOWN: exit 2 and nothing deleted' `
              ("$rc|" + (@(Get-ChildItem $lr -Directory | ForEach-Object Name | Sort-Object) -join ',')) '2|a,k,pinned,z'
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

    if ($fails) { Write-Output "gateway-live-prune: selftest FAILED ($fails of $cases)"; exit 1 }
    Write-Output "gateway-live-prune: selftest OK ($cases cases)"
    exit 0
}

if (-not $LiveRoot -or -not $Keep) { Write-Output 'gateway-live-prune: -LiveRoot and -Keep are required'; exit 2 }
if (-not (Test-Path -LiteralPath $LiveRoot)) { exit 0 }
$states = @()
if (Test-Path -LiteralPath $StateDir) {
    foreach ($f in Get-ChildItem -LiteralPath $StateDir -Filter '*.json' -File) {
        try { $states += (Get-Content -Raw -LiteralPath $f.FullName | ConvertFrom-Json) }
        catch {
            # A front may be mid-write (it writes temp + rename, so this is rare) or the file is
            # corrupt. Either way its pins are unknown: prune nothing this run, and say so.
            Write-Output ("gateway-live-prune: cannot read " + $f.Name + " - pins unknown, nothing pruned this run")
            exit 2
        }
    }
}
$cmdLines = @()
try {
    $cmdLines = @(Get-CimInstance Win32_Process -Filter "Name = 'dotnet.exe'" -ErrorAction Stop |
        Where-Object { $_.CommandLine -match 'Mcp\.Gateway\.dll' } | ForEach-Object { [string]$_.CommandLine })
} catch {
    Write-Output ('gateway-live-prune: cannot list processes (' + $_.Exception.Message + ') - nothing pruned this run')
    exit 2
}
$pinned = Get-PinnedBuildDirs -Root $LiveRoot -States $states -Alive { param($p, $s) Test-LiveFront $p $s } -CommandLines $cmdLines
$doomed = Select-PruneDirs -Dirs @(Get-ChildItem -LiteralPath $LiveRoot -Directory) -Keep $Keep -Pinned $pinned -KeepNewest $KeepNewest
foreach ($d in $doomed) {
    if ($DryRun) { Write-Output ('would prune ' + $d.FullName); continue }
    Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
}
if ($pinned.Count) { Write-Output ('gateway-live-prune: kept ' + $pinned.Count + ' build dir(s) a live gateway names') }
exit 0
