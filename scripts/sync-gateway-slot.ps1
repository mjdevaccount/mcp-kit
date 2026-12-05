<#
.SYNOPSIS
  Copy a Gateway build into the FIXED directory Claude Desktop launches the gateway from.

.DESCRIPTION
  WHY A FIXED SLOT, measured 2026-10-20. register.ps1 builds into a fresh Gateway/bin/live/<sha>/
  and writes that path into claude_desktop_config.json. Claude Desktop does not keep it: it
  rewrites the file from the copy it loaded at startup, and that copy pointed at
  Gateway/bin/Release/net8.0/Mcp.Gateway.dll -- a DLL last built 2026-09-06, with the
  pre-rotation CF secret in its env. Three Desktop restarts later every authenticated tool call was still a
  403, because each restart re-read the file Desktop itself had just put back. A fix that read
  the creds from the token file per request was merged and never ran in Desktop.

  So Desktop gets ONE path that never changes, and this script makes that path hold the current
  build. A path Desktop restores is then a path that is current.

  HOW IT COPIES OVER A LOCKED DIRECTORY. Every running gateway holds the slot's DLLs open, so the
  directory cannot be renamed and the files cannot be overwritten. Windows DOES allow renaming a
  loaded DLL (a mapped image refuses DELETE, not rename). So: phase 1 renames every file the new
  build replaces to <name>.pre-<build>-<run>; phase 2 copies the new build in. If anything fails
  in either phase, both are undone -- a slot of half-old, half-new assemblies would load and fail
  in ways nobody could read. The set-aside name is unique per RUN because a re-run of the same
  sha meets the previous run's set-aside file still mapped by a gateway. Leftover *.pre-* files
  are deleted once nothing holds them (each run tries).

  WHAT THIS DOES NOT FIX: a gateway already running keeps the build it mapped, and an assembly it
  loads LATER (.NET loads on first use) now resolves to the NEW file -- a mixed process that may
  throw on that first use. Such a gateway predates SLOT-BUILD.txt, and stale-process-scan.ps1
  counts it as stale_build (pre_front); it clears when its session ends. Since 2026-11-14 a
  gateway in the slot is a FRONT (Gateway.Front): it loads only itself and Mcp.Gateway.Front.dll,
  both at startup, and serves through a child from Gateway/bin/live/<build>/ -- an immutable
  directory -- which it replaces on each registration, so the mixed-process case no longer arises.

  SLOT-BUILD.txt in the slot names the build it holds, for session_handoff.py's MCP-DESKTOP line.

  Exit: 0 synced, 1 the slot could not be updated (left as it was), 2 bad arguments.
#>
[CmdletBinding()]
param(
    [string]$Source,
    [string]$Slot,
    [string]$BuildId,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

function Sync-GatewaySlot {
    param([string]$Source, [string]$Slot, [string]$BuildId)
    $res = [ordered]@{ ok = $false; unchanged = $false; copied = 0; renamed = 0; pruned = 0; error = $null }
    if (-not (Test-Path -LiteralPath $Source -PathType Container)) { $res.error = "source missing: $Source"; return $res }
    $null = New-Item -ItemType Directory -Force -Path $Slot
    $srcRoot = (Resolve-Path -LiteralPath $Source).Path.TrimEnd('\')
    $files = @(Get-ChildItem -LiteralPath $srcRoot -Recurse -File | ForEach-Object { $_.FullName.Substring($srcRoot.Length + 1) })

    # The slot ALREADY holds these bytes under this build id: touch nothing. Re-writing
    # SLOT-BUILD.txt would move the sync time past every running gateway, and the census and the
    # placement audit would call gateways that run this exact build stale (reviewer, 2026-10-20).
    $marker = Join-Path $Slot 'SLOT-BUILD.txt'
    if ((Test-Path -LiteralPath $marker) -and (Get-Content -LiteralPath $marker -Raw).Trim() -eq $BuildId) {
        $same = $true
        foreach ($rel in $files) {
            $dst = Join-Path $Slot $rel
            if (-not (Test-Path -LiteralPath $dst) -or
                (Get-FileHash -LiteralPath $dst).Hash -ne (Get-FileHash -LiteralPath (Join-Path $srcRoot $rel)).Hash) { $same = $false; break }
        }
        if ($same) { $res.ok = $true; $res.unchanged = $true; return $res }
    }
    # Unique PER RUN, not per build: re-running register.ps1 on the same clean sha must not collide
    # with the previous run's set-aside file, which a running gateway may still hold (a mapped
    # image cannot be deleted), and phase 1 never deletes one.
    $tag = '.pre-' + ($BuildId -replace '[^A-Za-z0-9_-]', '_') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    $moved = New-Object System.Collections.Generic.List[string]
    $copied = New-Object System.Collections.Generic.List[string]
    # Returns the rollback's verdict for the error text. A gateway starting mid-run can map a
    # just-copied file, which then refuses delete: the slot is then MIXED, never "restored".
    $undo = {
        param([string]$ok)
        $bad = 0
        foreach ($c in $copied) { try { [System.IO.File]::Delete($c) } catch { $bad++ } }
        foreach ($m in $moved) { try { [System.IO.File]::Move($m + $tag, $m) } catch { $bad++ } }
        if ($bad) { "ROLLBACK INCOMPLETE ($bad file(s)): the slot is MIXED; re-run register.ps1" } else { $ok }
    }
    # Phase 1: move every file this build replaces out of the way. All or nothing.
    foreach ($rel in $files) {
        $dst = Join-Path $Slot $rel
        if (-not (Test-Path -LiteralPath $dst)) { continue }
        try {
            [System.IO.File]::Move($dst, $dst + $tag)
            $moved.Add($dst)
        } catch {
            $msg = $_.Exception.Message
            $res.error = "cannot move aside $rel ($msg); " + (& $undo 'slot left as it was')
            return $res
        }
    }
    $res.renamed = $moved.Count

    # Phase 2: copy the new build in. A failure here (disk full, a locked SOURCE file) undoes
    # phase 1 too: the slot is the old build or the new one, never a mix.
    foreach ($rel in $files) {
        $dst = Join-Path $Slot $rel
        try {
            $dir = Split-Path -Parent $dst
            if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Force -Path $dir }
            [System.IO.File]::Copy((Join-Path $srcRoot $rel), $dst, $false)
            $copied.Add($dst)
        } catch {
            $msg = $_.Exception.Message
            $res.error = "cannot copy $rel ($msg); " + (& $undo 'slot restored to its previous build')
            return $res
        }
    }
    $res.copied = $copied.Count
    [System.IO.File]::WriteAllText((Join-Path $Slot 'SLOT-BUILD.txt'), $BuildId + "`n", (New-Object System.Text.UTF8Encoding $false))

    # Prune set-aside files nothing holds any more (a running gateway's stay until next run).
    Get-ChildItem -LiteralPath $Slot -Recurse -File -Filter '*.pre-*' | ForEach-Object {
        try { Remove-Item -LiteralPath $_.FullName -Force; $res.pruned++ } catch { }
    }
    $res.ok = $true
    return $res
}

function Invoke-SelfTest {
    $fail = 0
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('slot-selftest-' + [guid]::NewGuid().ToString('N'))
    try {
        $src = Join-Path $root 'src'; $slot = Join-Path $root 'slot'
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $src 'sub'), $slot
        Set-Content -LiteralPath (Join-Path $src 'a.dll') -Value 'new-a' -NoNewline
        Set-Content -LiteralPath (Join-Path $src 'sub\b.dll') -Value 'new-b' -NoNewline
        Set-Content -LiteralPath (Join-Path $slot 'a.dll') -Value 'old-a' -NoNewline

        # A file held the way the loader holds a DLL: readable, renameable, not overwritable.
        $held = [System.IO.File]::Open((Join-Path $slot 'a.dll'), 'Open', 'Read', ([System.IO.FileShare]'Read, Delete'))
        try {
            $r = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'abc123'
            if (-not $r.ok) { $fail++; Write-Host "SELFTEST FAIL a held (loaded) file blocked the sync: $($r.error)" }
            if ((Get-Content -LiteralPath (Join-Path $slot 'a.dll') -Raw) -ne 'new-a') { $fail++; Write-Host 'SELFTEST FAIL held a.dll was not replaced' }
            if ((Get-Content -LiteralPath (Join-Path $slot 'sub\b.dll') -Raw) -ne 'new-b') { $fail++; Write-Host 'SELFTEST FAIL new sub\b.dll not copied' }
            if ((Get-Content -LiteralPath (Join-Path $slot 'SLOT-BUILD.txt') -Raw).Trim() -ne 'abc123') { $fail++; Write-Host 'SELFTEST FAIL SLOT-BUILD.txt does not name the build' }
            # Not asserted: whether the prune deletes the held set-aside file. This handle allows
            # delete; a real mapped DLL image refuses it. Either way the holder keeps running.
        } finally { $held.Dispose() }

        # Next run: the holder is gone, so its set-aside file is pruned.
        $r = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'abc123'
        if (-not $r.ok -or @(Get-ChildItem -LiteralPath $slot -Filter 'a.dll.pre-*').Count) { $fail++; Write-Host 'SELFTEST FAIL an unheld set-aside file was not pruned' }

        # A REAL mapped image, as a running gateway holds its DLLs: the loader allows rename and
        # refuses delete, which no FileShare flag can imitate. A copy of a system DLL under a
        # private name is loaded with LoadLibrary and stays mapped across two syncs of the SAME
        # build id -- the per-build set-aside name collided here and aborted register.ps1.
        Add-Type -Namespace SlotTest -Name Native -MemberDefinition @'
[DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] public static extern IntPtr LoadLibraryW(string path);
[DllImport("kernel32.dll")] public static extern bool FreeLibrary(IntPtr h);
'@
        $sysDll = Join-Path $env:SystemRoot 'System32\version.dll'
        Copy-Item -LiteralPath $sysDll -Destination (Join-Path $slot 'm.dll')
        Set-Content -LiteralPath (Join-Path $src 'm.dll') -Value 'new-m' -NoNewline
        $h = [SlotTest.Native]::LoadLibraryW((Join-Path $slot 'm.dll'))
        if ($h -eq [IntPtr]::Zero) { $fail++; Write-Host 'SELFTEST FAIL setup: LoadLibrary of the slot copy failed' }
        try {
            $r = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'same1'
            if (-not $r.ok) { $fail++; Write-Host "SELFTEST FAIL a MAPPED image blocked the sync: $($r.error)" }
            if ((Get-Content -LiteralPath (Join-Path $slot 'm.dll') -Raw) -ne 'new-m') { $fail++; Write-Host 'SELFTEST FAIL the mapped m.dll was not replaced' }
            if (-not @(Get-ChildItem -LiteralPath $slot -Filter 'm.dll.pre-*').Count) { $fail++; Write-Host 'SELFTEST FAIL the prune deleted a MAPPED image (or the loader semantics changed)' }
            # Same id, different bytes (a dirty rebuild): must sync, not no-op, and not collide.
            Set-Content -LiteralPath (Join-Path $src 'm.dll') -Value 'newer-m' -NoNewline
            $r = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'same1'
            if ($r.unchanged) { $fail++; Write-Host 'SELFTEST FAIL same id with CHANGED bytes was treated as unchanged' }
            if (-not $r.ok) { $fail++; Write-Host "SELFTEST FAIL a re-run of the SAME build collided with the mapped set-aside file: $($r.error)" }
        } finally { if ($h -ne [IntPtr]::Zero) { $null = [SlotTest.Native]::FreeLibrary($h) } }
        Set-Content -LiteralPath (Join-Path $src 'a.dll') -Value 'newer-a' -NoNewline
        $null = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'def456'

        # Re-run of the identical build: a no-op that leaves SLOT-BUILD.txt's write time alone,
        # so gateways started after the last real sync are not re-classed stale.
        $markerPath = Join-Path $slot 'SLOT-BUILD.txt'
        $t0 = (Get-Item -LiteralPath $markerPath).LastWriteTimeUtc
        Start-Sleep -Milliseconds 50
        $r = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'def456'
        if (-not $r.ok -or -not $r.unchanged) { $fail++; Write-Host 'SELFTEST FAIL an identical re-sync was not a no-op' }
        if ((Get-Item -LiteralPath $markerPath).LastWriteTimeUtc -ne $t0) { $fail++; Write-Host 'SELFTEST FAIL an identical re-sync moved SLOT-BUILD.txt forward' }

        # Phase 2 failing (a SOURCE file nobody can read) restores the previous build in full.
        Set-Content -LiteralPath (Join-Path $src 'a.dll') -Value 'unreadable-a' -NoNewline
        $srcLock = [System.IO.File]::Open((Join-Path $src 'sub\b.dll'), 'Open', 'Read', 'None')
        try {
            $r = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'xyz000'
            if ($r.ok) { $fail++; Write-Host 'SELFTEST FAIL an unreadable source file reported ok' }
            if ((Get-Content -LiteralPath (Join-Path $slot 'a.dll') -Raw) -ne 'newer-a') { $fail++; Write-Host 'SELFTEST FAIL a phase-2 failure left a.dll from the half-copied build' }
            if ((Get-Content -LiteralPath (Join-Path $slot 'sub\b.dll') -Raw) -ne 'new-b') { $fail++; Write-Host 'SELFTEST FAIL a phase-2 failure lost sub\b.dll (left only as a set-aside copy)' }
            if ((Get-Content -LiteralPath (Join-Path $slot 'SLOT-BUILD.txt') -Raw).Trim() -ne 'def456') { $fail++; Write-Host 'SELFTEST FAIL a phase-2 failure rewrote SLOT-BUILD.txt' }
        } finally { $srcLock.Dispose() }

        # A file that CANNOT be moved (no delete sharing): nothing copied, earlier renames undone.
        Set-Content -LiteralPath (Join-Path $src 'a.dll') -Value 'newest-a' -NoNewline
        $lock = [System.IO.File]::Open((Join-Path $slot 'sub\b.dll'), 'Open', 'Read', 'Read')
        try {
            $r = Sync-GatewaySlot -Source $src -Slot $slot -BuildId 'ghi789'
            if ($r.ok) { $fail++; Write-Host 'SELFTEST FAIL an unmovable file reported ok' }
            if ((Get-Content -LiteralPath (Join-Path $slot 'a.dll') -Raw) -ne 'newer-a') { $fail++; Write-Host 'SELFTEST FAIL a failed sync left a.dll changed or missing (half-updated slot)' }
            if ((Get-Content -LiteralPath (Join-Path $slot 'SLOT-BUILD.txt') -Raw).Trim() -ne 'def456') { $fail++; Write-Host 'SELFTEST FAIL a failed sync rewrote SLOT-BUILD.txt' }
        } finally { $lock.Dispose() }

        $r = Sync-GatewaySlot -Source (Join-Path $root 'nope') -Slot $slot -BuildId 'x'
        if ($r.ok) { $fail++; Write-Host 'SELFTEST FAIL a missing source reported ok' }
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Host ('sync-gateway-slot selftest: ' + $(if ($fail) { "$fail failure(s)" } else { 'all pass' }))
    if ($fail) { exit 1 } else { exit 0 }
}

if ($SelfTest) { Invoke-SelfTest }
if (-not $Source -or -not $Slot -or -not $BuildId) { [Console]::Error.WriteLine('usage: sync-gateway-slot.ps1 -Source <dir> -Slot <dir> -BuildId <id> | -SelfTest'); exit 2 }
$r = Sync-GatewaySlot -Source $Source -Slot $Slot -BuildId $BuildId
if (-not $r.ok) { [Console]::Error.WriteLine('slot NOT updated: ' + $r.error); exit 1 }
if ($r.unchanged) { Write-Host ('       slot ' + $Slot + ' already = ' + $BuildId + ' (identical bytes; untouched)'); exit 0 }
Write-Host ('       slot ' + $Slot + ' = ' + $BuildId + ' (' + $r.copied + ' files, ' + $r.renamed + ' set aside, ' + $r.pruned + ' old pruned)')
exit 0
