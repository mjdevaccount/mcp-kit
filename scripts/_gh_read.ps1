# _gh_read.ps1 -- Read-GitHubApi: ONE way a PowerShell script reads the GitHub REST API (dot-source it).
# Tested by scripts/gh-read-selftest.ps1 (CI, Windows PowerShell 5.1 and pwsh).
#
# LOAD IT AFTER _native.ps1 (it calls Invoke-NativeBounded):
#
#     . (Join-Path $kitScripts '_native.ps1'); . (Join-Path $kitScripts '_gh_read.ps1')
#     $r = Read-GitHubApi 'repos/<owner>/<repo>/releases/latest'
#     $r.Json    the parsed reply, or $null when NEITHER path answered
#     $r.Via     'gh' | 'anonymous' | '' (nothing answered)
#     $r.Error   why each path that failed failed, in that path's own words ('' on a clean gh read)
#
# WHY IT EXISTS. A bare `Invoke-RestMethod https://api.github.com/...` is UNAUTHENTICATED: every
# such script on a network shares one 60-requests-an-hour budget per public IP with anything else
# asking GitHub anonymously. When that budget ran out under a scheduled audit, the read failed, the
# caller threw the reason away in an empty catch, and the audit reported OK with rc 0 while its own
# status said the upstream was unreachable -- a version never compared, reported as one current.
#
# THE AUTHENTICATED PATH FIRST. `gh api` rides the gh credential store (5000 an hour per user, the
# token never leaves gh -- nothing here reads, prints or passes it), the same way the Python side
# reads GitHub (scripts/gh_net.py). The anonymous request is the FALLBACK only: a machine where gh
# is missing or logged out still gets an answer, and when both fail, Error carries BOTH reasons,
# so "could not look" says why instead of a bare 'unreachable'.
#
# gh is bounded by WALL CLOCK (Invoke-NativeBounded, 20 s) because a gh that hangs on a TLS
# handshake would otherwise hold a Task Scheduler slot until the task's TimeLimit killed it, and a
# killed task writes no status at all -- worse than a failed read.
#
# INJECTABLE: -Gh takes the api path and returns an Invoke-Native-shaped object (.Out .Err .Rc);
# -Anon takes the path and returns the parsed object or THROWS. The defaults are the real calls.
#
# THIS FILE HAS NO param() BLOCK AND NO TOP-LEVEL CODE, ONLY FUNCTIONS (dot-sourced into the
# caller's scope -- see _native.ps1 for why a param() here would reset the caller's own).
# ASCII ONLY: PS 5.1 reads a BOM-less file as cp1252.

function Invoke-GhApiRead {
    # The real gh path: `gh api <path>`, bounded. gh not on PATH is a reason, not a crash.
    param([Parameter(Mandatory = $true)][string]$ApiPath)
    $exe = Get-Command gh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) {
        return [pscustomobject]@{ Out = [string[]]@(); Err = [string[]]@('gh is not on PATH'); Rc = $null }
    }
    return (Invoke-NativeBounded -FilePath $exe.Source -ArgumentList @('api', $ApiPath) -TimeoutSeconds 20)
}

function Invoke-AnonGitHubRead {
    # The fallback: the anonymous REST call the three scripts used to make inline. Throws on failure.
    param([Parameter(Mandatory = $true)][string]$ApiPath)
    return (Invoke-RestMethod "https://api.github.com/$ApiPath" -TimeoutSec 15 -ErrorAction Stop)
}

function Format-GhText {
    # One line, bounded, IPv4 addresses masked. GitHub's rate-limit body names the caller's public
    # IP ("API rate limit exceeded for <ip>"), and PS 7's Invoke-RestMethod puts that whole body in
    # its exception message; the reason lands in a status file and a summary line, which need the
    # words, not the address.
    param([string[]]$Lines)
    $text = (@($Lines | Where-Object { $_ -and $_.Trim() }) | ForEach-Object { $_.Trim() }) -join ' / '
    $text = $text -replace '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>'
    if ($text.Length -gt 240) { $text = $text.Substring(0, 240) + '...' }
    return $text
}

function ConvertTo-GhReason {
    # The failing tool's own words plus how it ended. A reason that is empty says so.
    param([string[]]$Lines, $Rc)
    $text = Format-GhText $Lines
    if (-not $text) { $text = 'no error text' }
    $rcText = if ($null -eq $Rc) { 'did not run to an exit code' } else { "rc=$Rc" }
    return "$text ($rcText)"
}

function Read-GitHubApi {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$ApiPath,
        [scriptblock]$Gh   = { param($p) Invoke-GhApiRead $p },
        [scriptblock]$Anon = { param($p) Invoke-AnonGitHubRead $p }
    )
    $why = @()
    $g = $null
    try { $g = & $Gh $ApiPath } catch { $why += 'gh: ' + (Format-GhText @([string]$_.Exception.Message)) }
    if ($g) {
        if ($g.Rc -eq 0) {
            $text = (@($g.Out) -join "`n")
            $json = $null
            try { $json = $text | ConvertFrom-Json } catch { $json = $null }
            if ($null -ne $json) {
                return [pscustomobject]@{ Json = $json; Via = 'gh'; Error = '' }
            }
            # gh's stderr is kept here too: an rc 0 with nothing parseable can be Invoke-NativeBounded
            # saying the pipe was never read, and "did not parse" alone would hide that.
            $ghSaid = Format-GhText @($g.Err)
            $why += 'gh: rc=0 but the reply did not parse as JSON' + $(if ($ghSaid) { " ($ghSaid)" } else { '' })
        } else {
            $why += 'gh: ' + (ConvertTo-GhReason @($g.Err) $g.Rc)
        }
    } elseif ($why.Count -eq 0) {
        $why += 'gh: the runner returned nothing'
    }
    try {
        $a = & $Anon $ApiPath
        if ($null -ne $a) {
            return [pscustomobject]@{ Json = $a; Via = 'anonymous'; Error = ($why -join '; ') }
        }
        $why += 'anonymous: empty reply'
    } catch {
        $why += 'anonymous: ' + (Format-GhText @([string]$_.Exception.Message))
    }
    return [pscustomobject]@{ Json = $null; Via = ''; Error = ($why -join '; ') }
}
