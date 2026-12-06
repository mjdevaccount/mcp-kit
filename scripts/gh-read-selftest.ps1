# gh-read-selftest.ps1 -- prove scripts/_gh_read.ps1's Read-GitHubApi on every branch, both directions.
#
# The reader's job is to answer from the AUTHENTICATED path first, fall back to the anonymous one,
# and never lose a reason: a read that failed silently is a version never compared, reported as
# current. So each branch is asserted by Via, by the parsed reply, AND by the words in Error:
#   1. gh answers: Via gh, the anonymous path is never asked, Error empty;
#   2. gh fails each way (rc != 0, rc 0 with junk, rc 0 with nothing + stderr, throws, returns
#      nothing) and the anonymous path answers: Via anonymous, Error carries gh's own words;
#   3. both fail: Json $null, Via '', Error carries BOTH reasons;
#   4. the reason text: an IPv4 address is masked, a long body is bounded, an empty one says so,
#      an Rc of $null says it never reached an exit code;
#   5. gh not on PATH is a REASON from the real runner, not a crash.
# Exit 0 = all pass, 1 = a case failed, 2 = could not run.
$ErrorActionPreference = 'Stop'
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }
try { . (Join-Path $PSScriptRoot '_gh_read.ps1'); $null = Get-Command Read-GitHubApi -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _gh_read.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }

$fails = New-Object System.Collections.Generic.List[string]
$cases = 0
function Assert-Read([string]$label, $r, [string]$wantVia, [string]$wantTag, [string[]]$errNeedles) {
    $script:cases++
    $tag = if ($null -ne $r.Json) { [string]$r.Json.tag_name } else { '' }
    $ok = ($r.Via -eq $wantVia) -and ($tag -eq $wantTag)
    if ($errNeedles) { foreach ($n in $errNeedles) { $ok = $ok -and ($r.Error -like "*$n*") } } else { $ok = $ok -and (-not $r.Error) }
    if ($wantVia -eq '') { $ok = $ok -and ($null -eq $r.Json) }
    if (-not $ok) {
        $fails.Add(("{0}: got via '{1}' tag '{2}' error '{3}'; want via '{4}' tag '{5}' error ~'{6}'" -f `
                    $label, $r.Via, $tag, $r.Error, $wantVia, $wantTag, ($errNeedles -join "' + '")))
    }
}

$relJson = '{"tag_name":"v9.9.9","published_at":"2026-01-02T03:04:05Z"}'
$ghOk    = { param($p) [pscustomobject]@{ Out = @($relJson); Err = @(); Rc = 0 } }
$ghRate  = { param($p) [pscustomobject]@{ Out = @('{"message":"API rate limit exceeded"}'); Err = @('gh: API rate limit exceeded (HTTP 403)'); Rc = 1 } }
$ghJunk  = { param($p) [pscustomobject]@{ Out = @('<html>'); Err = @(); Rc = 0 } }
$ghPipe  = { param($p) [pscustomobject]@{ Out = @(); Err = @('stdout NOT READ: a process still holds the pipe'); Rc = 0 } }
$ghThrow = { param($p) throw 'gh exploded' }
$ghNull  = { param($p) $null }
$ghMute  = { param($p) [pscustomobject]@{ Out = @(); Err = @(); Rc = 1 } }
$ghHung  = { param($p) [pscustomobject]@{ Out = @(); Err = @('killed at the wall clock'); Rc = $null } }
$ghLong  = { param($p) [pscustomobject]@{ Out = @(); Err = @('x' * 400); Rc = 1 } }
$anonOk  = { param($p) $relJson | ConvertFrom-Json }
$anonNo  = { param($p) throw 'The remote server returned an error: (403) Forbidden.' }
$anonIp  = { param($p) throw 'API rate limit exceeded for 203.0.113.7. (But here is the good news...)' }
$anonNil = { param($p) $null }
$anonBad = { param($p) throw 'the anonymous path should not have been asked' }

# 1. the authenticated path answers -- and is asked for the path it was given
Assert-Read 'gh answers, anonymous never asked' (Read-GitHubApi 'repos/o/r/releases/latest' -Gh $ghOk -Anon $anonBad) 'gh' 'v9.9.9' @()
$script:asked = ''
$null = Read-GitHubApi 'repos/o/r/releases/latest' -Gh { param($p) $script:asked = $p; [pscustomobject]@{ Out = @($relJson); Err = @(); Rc = 0 } } -Anon $anonBad
$cases++; if ($script:asked -ne 'repos/o/r/releases/latest') { $fails.Add("gh was asked for [$script:asked], not the path given") }

# 2. gh fails, the anonymous path answers, gh's reason is kept
Assert-Read 'gh rc 1 -> anonymous'          (Read-GitHubApi 'p' -Gh $ghRate  -Anon $anonOk) 'anonymous' 'v9.9.9' @('gh: gh: API rate limit exceeded (HTTP 403) (rc=1)')
Assert-Read 'gh rc 0 junk -> anonymous'     (Read-GitHubApi 'p' -Gh $ghJunk  -Anon $anonOk) 'anonymous' 'v9.9.9' @('did not parse as JSON')
Assert-Read 'gh throws -> anonymous'        (Read-GitHubApi 'p' -Gh $ghThrow -Anon $anonOk) 'anonymous' 'v9.9.9' @('gh: gh exploded')
Assert-Read 'gh returns nothing -> said'    (Read-GitHubApi 'p' -Gh $ghNull  -Anon $anonOk) 'anonymous' 'v9.9.9' @('gh: the runner returned nothing')

# 3. both fail: no reply, both reasons
Assert-Read 'both fail: both reasons'       (Read-GitHubApi 'p' -Gh $ghRate  -Anon $anonNo) '' '' @('gh: gh: API rate limit', 'anonymous: The remote server returned an error: (403)')
Assert-Read 'anonymous empty reply said'    (Read-GitHubApi 'p' -Gh $ghRate  -Anon $anonNil) '' '' @('anonymous: empty reply')
Assert-Read 'rc 0 + nothing keeps stderr'   (Read-GitHubApi 'p' -Gh $ghPipe  -Anon $anonIp) '' '' @('did not parse as JSON (stdout NOT READ')

# 4. the reason text
Assert-Read 'an IPv4 address is masked'     (Read-GitHubApi 'p' -Gh $ghPipe -Anon $anonIp) '' '' @('exceeded for <ip>.')
$cases++; if ((Read-GitHubApi 'p' -Gh $ghPipe -Anon $anonIp).Error -like '*203.0.113.7*') { $fails.Add('a public IP leaked into the reason') }
Assert-Read 'empty stderr says so'          (Read-GitHubApi 'p' -Gh $ghMute -Anon $anonNo) '' '' @('gh: no error text (rc=1)')
Assert-Read 'no exit code says so'          (Read-GitHubApi 'p' -Gh $ghHung -Anon $anonNo) '' '' @('killed at the wall clock (did not run to an exit code)')
$long = (Read-GitHubApi 'p' -Gh $ghLong -Anon $anonNo).Error
$cases++; if ($long -notlike ('gh: ' + ('x' * 240) + '... (rc=1)*')) { $fails.Add("a long reason is not bounded to 240 + '...': [$($long.Substring(0, [Math]::Min(80, $long.Length)))...]") }

# 5. the real runner with no gh on PATH: a reason, no throw, no exit code
$empty = Join-Path ([IO.Path]::GetTempPath()) ("gh-read-selftest-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $empty
$savedPath = $env:PATH
try {
    $env:PATH = $empty
    $g = Invoke-GhApiRead 'repos/o/r/releases/latest'
} finally { $env:PATH = $savedPath; Remove-Item -LiteralPath $empty -Recurse -Force -ErrorAction SilentlyContinue }
$cases++; if ($null -ne $g.Rc -or ($g.Err -join ' ') -notlike '*not on PATH*') { $fails.Add("gh missing: got rc '$($g.Rc)' err '$($g.Err -join ' ')'") }

if ($fails.Count) {
    foreach ($f in $fails) { [Console]::Error.WriteLine("gh-read selftest FAIL: $f") }
    exit 1
}
Write-Output "gh-read: selftest OK ($cases cases: gh first, five gh failures fall back with gh's words, both-fail keeps both reasons, IP masked, reason bounded, gh missing is a reason)"
exit 0
