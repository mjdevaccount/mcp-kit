# _githead.ps1 -- read a checkout's HEAD commit from its FILES (dot-source it).
#
#   . (Join-Path $PSScriptRoot '_githead.ps1')
#   $sha = Get-GitHead C:\path\to\checkout     # 40-hex sha, or $null when it cannot be read
#
# A pin check runs on every scheduled-task start (run-python-task.ps1 -PinFile), and spawning git
# there is a process per run on a box that runs dozens an hour. So HEAD is read the way git
# itself stores it: .git as a directory or (a worktree) a 'gitdir:' file; HEAD as a sha (detached,
# which is how a pinned checkout sits) or a 'ref:'; the ref loose in the git dir, loose in the
# COMMON dir (a worktree keeps its refs there), or in packed-refs. Anything else is $null, never a
# guess: the caller turns $null into "could not look" (exit 2), not into a pass.

function Get-GitHead([string]$Root) {
    $gitPath = Join-Path $Root '.git'
    if (Test-Path -LiteralPath $gitPath -PathType Leaf) {
        $line = [IO.File]::ReadAllText($gitPath).Trim()
        if ($line -notmatch '^gitdir:\s*(.+)$') { return $null }
        $gitDir = $Matches[1]
        if (-not [IO.Path]::IsPathRooted($gitDir)) { $gitDir = Join-Path $Root $gitDir }
    } elseif (Test-Path -LiteralPath $gitPath -PathType Container) {
        $gitDir = $gitPath
    } else { return $null }
    $headFile = Join-Path $gitDir 'HEAD'
    if (-not (Test-Path -LiteralPath $headFile)) { return $null }
    $head = [IO.File]::ReadAllText($headFile).Trim()
    if ($head -match '^[0-9a-f]{40}$') { return $head }
    if ($head -notmatch '^ref:\s*(\S+)$') { return $null }
    $ref = $Matches[1]
    $common = $gitDir
    $cd = Join-Path $gitDir 'commondir'
    if (Test-Path -LiteralPath $cd) {
        $c = [IO.File]::ReadAllText($cd).Trim()
        $common = if ([IO.Path]::IsPathRooted($c)) { $c } else { Join-Path $gitDir $c }
    }
    foreach ($d in @($gitDir, $common)) {
        $loose = Join-Path $d $ref
        if (Test-Path -LiteralPath $loose -PathType Leaf) {
            $sha = [IO.File]::ReadAllText($loose).Trim()
            if ($sha -match '^[0-9a-f]{40}$') { return $sha }
            return $null
        }
    }
    $packed = Join-Path $common 'packed-refs'
    if (Test-Path -LiteralPath $packed) {
        foreach ($l in [IO.File]::ReadAllLines($packed)) {
            if ($l -match "^([0-9a-f]{40}) $([regex]::Escape($ref))$") { return $Matches[1] }
        }
    }
    return $null
}
