# _status.ps1 -- the one writer of a scheduled check's posture-schema status file.
# Dot-source it, then: Write-PostureStatus -Path $StatusPath -Body @{ state = ...; findings = @() }
#
# Python readers (a dashboard, a session brief) json.load these files, so they must be valid JSON
# with no BOM: Windows PowerShell's -Encoding UTF8 writes one and Python's json.loads refuses it.
# Written to a .tmp and moved over, so a reader never sees half a file.

function Write-PostureStatus([string]$Path, [hashtable]$Body) {
    $Body.checked_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    New-Item -ItemType Directory -Force -Path (Split-Path $Path) | Out-Null
    $tmp = "$Path.tmp"
    [IO.File]::WriteAllText($tmp, ($Body | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
    Move-Item -Force $tmp $Path
}
