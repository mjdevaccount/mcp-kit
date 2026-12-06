# native-call-lint.ps1 -- the EIGHTH hand-rolled EAP fix must fail CI, not wait to be rediscovered.
#
# WHY. Under $ErrorActionPreference = 'Stop', Windows PowerShell 5.1 turns a native command's
# first stderr line into a TERMINATING error whenever that stderr is redirected (2>$null, 2>&1,
# *>$null). Seven scripts were fixed by hand, one at a time, each rediscovered live; a
# thirteen-file try/catch variant guarded the registrars; three more sites were never fixed. The
# shared fix is Invoke-Native in scripts/_native.ps1. A helper nothing requires is prose again --
# the rule a memory file recorded and four scripts still broke -- so this file is what makes the
# helper the only way through.
#
# RULES, all read from the AST (never a grep: comments and here-strings are not code, and the
# remote-host audits carry whole remote scripts inside here-strings that run under EAP 'Continue'):
#
#   N1  In a file that sets $ErrorActionPreference = 'Stop' anywhere (quoted, any case, or the
#       ActionPreference enum), no command or expression outside an Invoke-Native block --
#       `(git x) 2>$null` and `$(git x) 2>&1` included -- may redirect the ERROR stream
#       (2>, 2>&1, *>, *>&1). The redirect is
#       not a suppression under 'Stop'; it is the trigger. Cmdlets included -- their errors are
#       terminating under 'Stop' with or without it, so the redirect is a lie on the page either
#       way. A redirect INSIDE an Invoke-Native block is flagged too: it throws away the .Err
#       the helper exists to return.
#   N2  In such a file, no assignment may move $ErrorActionPreference off 'Stop'. That is the
#       hand-rolled fix's signature (save, 'Continue', call, restore); the next one is the
#       eighth copy, and it goes through the helper instead.
#   N3  A file that calls Invoke-Native loads it with THE load line -- verbatim (whitespace aside),
#       as a top-level statement, BEFORE its first call -- and never defines its own Invoke-Native.
#       That line dot-sources the helper, asks Get-Command for the function, and exits 2 from an
#       untyped catch, so a missing, unparseable or EMPTY helper is "did not look" (2), never the
#       findings code (1). The rule PINS the line instead of describing it: two review rounds on
#       the first consumer's PR each found shapes that passed a description and still exited 1 (an empty
#       helper; a Write-Error catch; then a typed catch, a probe inside a scriptblock, and a
#       failing cmdlet in the catch). A list of forbidden shapes is never finished.
#   N4  _native.ps1 itself has no param() block and nothing at top level but functions.
#       Dot-sourcing runs its top level in the CALLER'S scope, so a param([switch]$SelfTest)
#       there would silently reset every caller's own $SelfTest.
#   N5  A file that calls bare ssh/scp loads _native.ps1 with THE load line before the first such
#       call, and never calls ssh.exe/scp.exe by bare name (not pinned; resolves through PATH). The helper defines ssh/scp as functions pinned to
#       $env:SystemRoot\System32\OpenSSH; without it the name resolves through PATH, and a
#       PowerShell launched from Git Bash inherits ~/.local/winssh-bin (an extensionless sh shim:
#       ShellExecute, no output, NO exit code) and MSYS ssh.exe (no agent) ahead of System32.
#       Measured 2026-10-20: a remote-host audit read "rc=" (empty) for a host Git Bash reached.
#
# WHAT IT CANNOT SEE, stated so an absence is a decision. An UNREDIRECTED native call under
# 'Stop' is not flagged: measured 2026-09-21, `$x = & git no-such-subcmd` under 'Stop' does NOT
# throw in a 5.1 host (console or redirected) -- stderr passes through and $LASTEXITCODE is set.
# Such a call still dies if the EXECUTABLE is missing (CommandNotFoundException), and telling a
# native from a cmdlet statically would need a hand-kept list of names, which is the allow-list
# shape this lint exists to stop paying for. So: redirect = flagged; bare call = the author's judgement.
#
# Exit: 0 clean, 1 findings (or a selftest case failed), 2 could not look.
#   native-call-lint.ps1             scan every tracked scripts/**.ps1 of THIS repo
#   native-call-lint.ps1 -Root <repo> -LoadLines <file>
#                                    scan a CONSUMER's tracked scripts/**.ps1. Its scripts load the
#                                    helper from this kit through their own bootstrap, so their load
#                                    line differs; -LoadLines names the consumer's file of extra
#                                    canonical lines (one per line, # comments), each pinned verbatim
#                                    like the built-in one and held to the same exits-2 contract.
#   native-call-lint.ps1 -SelfTest   prove the helper against REAL native processes, then prove
#                                    every rule fires on the bad shape and passes the good one
#
# ASCII ONLY: no BOM, so PS 5.1 reads this file as cp1252.
param([switch]$SelfTest, [string]$Root = '', [string]$LoadLines = '')

$ErrorActionPreference = 'Stop'
trap {
    [Console]::Error.WriteLine("native-call-lint: CANNOT RUN -- crashed before finishing: $_")
    exit 2
}
try { . (Join-Path $PSScriptRoot '_native.ps1'); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }

$HelperName = '_native.ps1'
# THE load line, verbatim. N3 compares callers against it and the selftest checks the helper's
# own header quotes it, so the documented line and the enforced line cannot drift apart. The
# second form is the same line one directory down (scripts\<subdir>).
$CanonicalLoads = @(
    'try { . (Join-Path $PSScriptRoot ''_native.ps1''); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }'
)
$CanonicalLoads += $CanonicalLoads[0].Replace('(Join-Path $PSScriptRoot ', '(Join-Path (Split-Path -Parent $PSScriptRoot) ')
# A CONSUMER'S LINES (-LoadLines): read, never guessed. An unreadable or EMPTY file is "did not look":
# a consumer whose every load line is suddenly non-canonical would otherwise read as N3 findings
# on every file, or -- worse -- a file that lists nothing would quietly drop the consumer's pin.
if ($LoadLines) {
    try { $extra = @(Get-Content -LiteralPath $LoadLines -ErrorAction Stop | Where-Object { $_.Trim() -and -not $_.TrimStart().StartsWith('#') }) }
    catch { [Console]::Error.WriteLine("native-call-lint: cannot read -LoadLines ${LoadLines}: $($_.Exception.Message) - nothing was checked"); exit 2 }
    if ($extra.Count -eq 0) { [Console]::Error.WriteLine("native-call-lint: -LoadLines $LoadLines lists no line - nothing was checked"); exit 2 }
    $CanonicalLoads += $extra
}

function Get-NormalizedText([string]$Text) { return (($Text -replace '\s+', ' ').Trim()) }

function Test-InsideNativeBlock([System.Management.Automation.Language.Ast]$Node) {
    $p = $Node.Parent
    while ($p) {
        if ($p -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and
            $p.Parent -is [System.Management.Automation.Language.CommandAst] -and
            $p.Parent.GetCommandName() -eq 'Invoke-Native') { return $true }
        $p = $p.Parent
    }
    return $false
}

# Is this right-hand side 'Stop'? Quoted either way, any case, or the enum spelled out --
# `[System.Management.Automation.ActionPreference]::Stop` was invisible to the first cut, which
# then ran neither N1 nor N2 on the file (review of the first consumer's PR).
function Test-StopText([string]$Text) {
    $t = $Text.Trim()
    return ($t -match "^['`"]Stop['`"]$" -or $t -match '\]\s*::\s*Stop$' -or $t -match "^\[[^\]]+\]\s*['`"]Stop['`"]$")
}

function Get-EapAssignments([System.Management.Automation.Language.Ast]$Ast) {
    return @($Ast.FindAll({
        param($n)
        $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $n.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $n.Left.VariablePath.UserPath -match '(^|:)ErrorActionPreference$'
    }, $true))
}

function Test-SetsStop([System.Management.Automation.Language.Ast]$Ast) {
    return (@(Get-EapAssignments $Ast | Where-Object { Test-StopText $_.Right.Extent.Text }).Count -gt 0)
}

# Every finding for one file. $Name is only used in messages and to recognise the helper.
function Get-NativeFindings([string]$Name, [System.Management.Automation.Language.ScriptBlockAst]$Ast) {
    $out = New-Object System.Collections.Generic.List[string]
    $isHelper = ((Split-Path -Leaf $Name) -eq $HelperName)
    $stop = Test-SetsStop $Ast

    if ($isHelper) {
        # N4
        if ($Ast.ParamBlock) {
            $out.Add("${Name}:$($Ast.ParamBlock.Extent.StartLineNumber): N4 $HelperName has a param() block -- dot-sourcing it resets the caller's own parameters of the same name")
        }
        foreach ($st in @($Ast.EndBlock.Statements)) {
            if ($st -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $out.Add("${Name}:$($st.Extent.StartLineNumber): N4 top-level code in $HelperName runs in every CALLER'S scope when dot-sourced -- only function definitions belong here")
            }
        }
        $defs = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Native' }, $true))
        if ($defs.Count -ne 1) {
            $out.Add("${Name}:1: N4 $HelperName must define Invoke-Native exactly once (found $($defs.Count))")
        }
        # N5 trusts the load to pin the transport; a helper that lost the pin makes N5 a guard
        # that passes while every bare ssh resolves through PATH again.
        foreach ($t in @('ssh', 'scp')) {
            $pin = @($Ast.EndBlock.Statements | Where-Object {
                $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -eq $t -and
                $_.Body.Extent.Text -match ('System32\\OpenSSH\\' + $t + '\.exe')
            })
            if ($pin.Count -ne 1) {
                $out.Add("${Name}:1: N4 $HelperName must define $t exactly once, pinned to System32\OpenSSH\$t.exe -- N5 relies on it")
            }
        }
        return , $out.ToArray()
    }

    $cmds = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
    # N1 reads CommandBaseAst, not CommandAst: `$x = (git status) 2>$null` and `$(git status) 2>&1`
    # carry the redirect on a CommandExpressionAst, and die exactly the same way (found in review).
    $redirectable = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandBaseAst] }, $true))

    if ($stop) {
        # N1
        foreach ($c in $redirectable) {
            foreach ($r in @($c.Redirections)) {
                $from = $r.FromStream
                if ($from -ne [System.Management.Automation.Language.RedirectionStream]::Error -and
                    $from -ne [System.Management.Automation.Language.RedirectionStream]::All) { continue }
                $line = $c.Extent.StartLineNumber
                $text = ($c.Extent.Text -split "`n")[0].Trim()
                if ($text.Length -gt 70) { $text = $text.Substring(0, 70) + '...' }
                if (Test-InsideNativeBlock $c) {
                    $out.Add("${Name}:${line}: N1 '$($r.Extent.Text)' inside an Invoke-Native block discards the stderr .Err exists to return -- drop the redirect: $text")
                } else {
                    $out.Add("${Name}:${line}: N1 '$($r.Extent.Text)' under EAP 'Stop' is TERMINATING on the first stderr line in PS 5.1, not a suppression -- call it through Invoke-Native: $text")
                }
            }
        }
        # N2
        $flips = @(Get-EapAssignments $Ast | Where-Object { -not (Test-StopText $_.Right.Extent.Text) })
        foreach ($f in $flips) {
            $out.Add("${Name}:$($f.Extent.StartLineNumber): N2 '$($f.Extent.Text)' moves EAP off 'Stop' by hand -- the hand-rolled fix this repo copied seven times; use Invoke-Native")
        }
    }

    # N3
    $calls = @($cmds | Where-Object { $_.GetCommandName() -eq 'Invoke-Native' })
    $localDefs = @($Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-Native' }, $true))
    foreach ($d in $localDefs) {
        $out.Add("${Name}:$($d.Extent.StartLineNumber): N3 defines its own Invoke-Native -- a second copy is how the first seven started disagreeing; dot-source $HelperName")
    }
    if ($calls.Count -gt 0) {
        $x = Get-LoadFinding $Name $Ast $calls 'N3' 'calls Invoke-Native' 'Invoke-Native call'
        if ($x) { $out.Add($x) }
    }

    # N5. A full path (`& "$env:SystemRoot\...\ssh.exe"`) is pinned already and is not a bare name.
    # `ssh.exe` by bare name is refused OUTRIGHT, load or not: the pins are named ssh/scp, so
    # `ssh.exe` still resolves through PATH -- MSYS Git\usr\bin\ssh.exe under a bash-inherited
    # PATH, which cannot reach the Windows agent (found in review).
    foreach ($c in @($cmds | Where-Object { @('ssh.exe', 'scp.exe') -contains [string]$_.GetCommandName() })) {
        $out.Add("${Name}:$($c.Extent.StartLineNumber): N5 bare $([string]$c.GetCommandName()) resolves through PATH even with $HelperName loaded (MSYS ssh.exe from a Git Bash, no agent) -- call ssh/scp, which the helper pins")
    }
    $sshCalls = @($cmds | Where-Object { @('ssh', 'scp') -contains [string]$_.GetCommandName() })
    if ($sshCalls.Count -gt 0) {
        $x = Get-LoadFinding $Name $Ast $sshCalls 'N5' "calls bare $([string]$sshCalls[0].GetCommandName()) (line $($sshCalls[0].Extent.StartLineNumber))" 'bare ssh/scp call'
        if ($x) { $out.Add("$x -- only the load pins the Windows OpenSSH binary; launched from a Git Bash the name resolves to the winssh-bridge sh shim, which sets NO exit code") }
    }
    return , $out.ToArray()
}

# THE LINE IS PINNED, NOT DESCRIBED. Two rounds of review each found load lines that passed a
# list of bad shapes and still exited 1 on some broken helper -- a Write-Error catch, then a
# TYPED catch, a probe inside a scriptblock, a failing cmdlet in the catch. A list of what
# must not appear is never finished; the one line measured to exit 2 on a missing,
# unparseable AND empty helper is. Whitespace-insensitive, top-level only. $null = loaded in time.
function Get-LoadFinding([string]$Name, $Ast, $Calls, [string]$Rule, [string]$What, [string]$Noun) {
    $firstCall = ($Calls | ForEach-Object { $_.Extent.StartOffset } | Measure-Object -Minimum).Minimum
    $canon = @($CanonicalLoads | ForEach-Object { Get-NormalizedText $_ })
    $loads = @($Ast.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and
        ($canon -contains (Get-NormalizedText $_.Extent.Text))
    })
    if ($loads.Count -eq 0) {
        return "${Name}:1: $Rule $What without THE load line, verbatim at top level (the one in the $HelperName header) -- every other shape reviewed so far exits 1, the FINDINGS code, on some broken helper"
    }
    if ($loads[0].Extent.StartOffset -gt $firstCall) {
        return "${Name}:$($loads[0].Extent.StartLineNumber): $Rule the guarded load comes AFTER the first $Noun -- move it up"
    }
    return $null
}

function Get-FindingsFromText([string]$Name, [string]$Text) {
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tok, [ref]$err)
    if ($err -and $err.Count -gt 0) { throw "fixture $Name does not parse: $($err[0].Message)" }
    return , (Get-NativeFindings $Name $ast)
}

# =============================================================================================
if ($SelfTest) {
    $fail = 0
    function Check([string]$Label, [bool]$Ok, [string]$Detail = '') {
        if ($Ok) { Write-Output "  ok    $Label" }
        else { Write-Output "  FAIL  $Label $Detail"; $script:fail++ }
    }
    $isWin = ($env:OS -eq 'Windows_NT')
    $ps51 = ($PSVersionTable.PSVersion.Major -eq 5)
    Write-Output "native-call-lint selftest on PowerShell $($PSVersionTable.PSVersion) ($(if ($ps51) { 'the production host' } else { 'not the production host: the negative control is informational here' }))"

    if (-not $isWin) {
        # The proofs need a REAL native writing REAL stderr. A stub function cannot express the
        # failure (it never produces a NativeCommandError), and a selftest that skips its cases
        # must not report success.
        [Console]::Error.WriteLine('native-call-lint selftest: needs Windows (cmd.exe) for the native proofs - NOT run')
        exit 2
    }

    Write-Output '-- A. the helper, against real native processes --'
    $r = Invoke-Native { cmd /c "echo out1& echo warn 1>&2& echo out2& exit 0" }
    Check 'A1 stderr on a SUCCESS: returns, Rc 0' ($r.Rc -eq 0) "rc=[$($r.Rc)]"
    Check 'A1 stdout lines in .Out' ((@($r.Out) -join ',') -eq 'out1,out2') "out=[$($r.Out -join ',')]"
    Check 'A1 stderr lines in .Err' ((@($r.Err) -join ',').Trim() -eq 'warn') "err=[$($r.Err -join ',')]"
    # .All is BOTH streams, each in its own order. NOT a cross-stream order: stdout and stderr are
    # separate pipes, and the first draft of this case asserted out1,warn,out2 and got
    # out1,out2,warn on the next run. The old `2>&1 | Out-String` had the same non-guarantee.
    $allT = @(@($r.All) | ForEach-Object { $_.Trim() })
    Check 'A1 .All holds both streams, each in its own order' (($allT.Count -eq 3) -and ($allT -contains 'warn') -and
        ((@($allT | Where-Object { $_ -ne 'warn' }) -join ',') -eq 'out1,out2')) "all=[$($r.All -join ',')]"
    Check 'A1 caller EAP still Stop after the call' ($ErrorActionPreference -eq 'Stop')

    $r = Invoke-Native { cmd /c "exit 7" }
    Check 'A2 nonzero exit is a result, not a throw: Rc 7' ($r.Rc -eq 7) "rc=[$($r.Rc)]"
    Check 'A4 empty .Out is an ARRAY of 0, not $null' (($r.Out -is [array]) -and @($r.Out).Count -eq 0 -and ($r.Err -is [array]))

    $global:LASTEXITCODE = 9
    $r = Invoke-Native { no-such-exe-native-call-lint --x }
    Check 'A3 missing exe: Rc is $null (never ran), not a stale exit code' ($null -eq $r.Rc) "rc=[$($r.Rc)]"
    Check 'A3 missing exe: the reason is in .Err' (@($r.Err).Count -ge 1 -and ($r.Err -join ' ') -match 'not recognized')
    Check 'A3 "never ran" reads as failure through the usual test' ($r.Rc -ne 0)

    $r = Invoke-Native { throw 'boom' }
    Check 'A5 a throwing block returns Rc $null with the message' (($null -eq $r.Rc) -and (($r.Err -join '') -eq 'boom'))
    $stillStops = $false
    try { Get-Item -LiteralPath 'C:\no\such\native-call-lint\path' | Out-Null } catch { $stillStops = $true }
    Check 'A5 after a throwing block the caller still STOPS on a cmdlet error' $stillStops

    $argv = @('/c', 'echo', 'splatted')
    $r = Invoke-Native { cmd @argv }
    Check 'A6 caller variables and splatting resolve inside the block' ((@($r.Out) -join '').Trim() -eq 'splatted') "out=[$($r.Out -join ',')]"

    # A9 is the case the review's MUTANTS survived: deleting the "cleared first" line, or defaulting
    # a $null Rc to 0, both passed every case above, because A3 and A5 reach Rc through the catch.
    # A block that runs NO native and does not throw is the path through the try that reads
    # $LASTEXITCODE -- it must say "never ran", not hand back the previous command's 9, and not 0.
    $global:LASTEXITCODE = 9
    $r = Invoke-Native { 'no native here' }
    Check 'A9 a block that ran no native: Rc $null, not the stale 9 and not 0' ($null -eq $r.Rc) "rc=[$($r.Rc)]"
    Check 'A9 ...and its pipeline output still lands in .Out' ((@($r.Out) -join '') -eq 'no native here')

    # A10: the PATH a PowerShell inherits from Git Bash, rebuilt for real -- an extensionless sh shim
    # named `ssh` FIRST, byte-for-byte what winssh_bridge.py installs. The control proves the poison
    # wins PATH resolution (otherwise the rest proves nothing); then the pinned function must still
    # run the Windows binary and hand back REAL exit codes. The shim itself is never executed: its
    # ShellExecute is the silent no-rc failure, and on a host with a handler it could open a window.
    $poison = Join-Path ([IO.Path]::GetTempPath()) ("native-call-lint-ssh-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $poison | Out-Null
    $savedPath = $env:Path
    try {
        [IO.File]::WriteAllText((Join-Path $poison 'ssh'), "#!/bin/sh`nexec /c/Windows/System32/OpenSSH/ssh.exe `"`$@`"`n", [Text.Encoding]::ASCII)
        $env:Path = "$poison;$savedPath"
        $app = @(Get-Command ssh -CommandType Application -ErrorAction SilentlyContinue)
        $won = (($app.Count -ge 1) -and ($app[0].Source -eq (Join-Path $poison 'ssh')))
        # Measured on 5.1 (the production host). pwsh's discovery of extensionless files was not.
        if ($ps51) { Check 'A10 control: the extensionless shim wins PATH resolution for `ssh`' $won "first=[$(if ($app.Count) { $app[0].Source })]" }
        else { Write-Output "  info  A10 control on this host: the extensionless shim $(if ($won) { 'wins' } else { 'does NOT win' }) PATH resolution (5.1: wins)" }
        Check 'A10 `ssh` resolves to the pinned FUNCTION, not PATH' ((Get-Command ssh).CommandType -eq 'Function')
        $r = Invoke-Native { ssh -V }
        Check 'A10 ssh -V through the poisoned PATH: Rc 0, the Windows OpenSSH banner in .Err' (($r.Rc -eq 0) -and (($r.Err -join ' ') -match 'OpenSSH_for_Windows')) "rc=[$($r.Rc)] err=[$($r.Err -join ',')]"
        $r = Invoke-Native { ssh -o BatchMode=yes -o ConnectTimeout=3 -p 9 127.0.0.1 exit }
        Check 'A10 a refused connection is Rc 255, not $null' ($r.Rc -eq 255) "rc=[$($r.Rc)] err=[$($r.Err -join ',')]"
        $r = Invoke-Native { scp }
        Check 'A10 scp is pinned too: a usage error is a real nonzero Rc' (($null -ne $r.Rc) -and ($r.Rc -ne 0)) "rc=[$($r.Rc)]"
    } finally {
        $env:Path = $savedPath
        Remove-Item -LiteralPath $poison -Recurse -Force -ErrorAction SilentlyContinue
    }

    # A11 Invoke-NativeBounded, BOTH directions: a command that finishes keeps its Rc and both
    # streams (and an argument with spaces and an embedded quote arrives intact), and a command
    # that does not finish is KILLED at the bound -- .TimedOut, .Rc $null, and the process gone.
    # The kill half is the one that matters: the bug was a child that outlived everything.
    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $r = Invoke-NativeBounded -FilePath $cmdExe -ArgumentList @('/c', 'echo out & echo warn 1>&2 & exit 3') -TimeoutSeconds 20
    Check 'A11 a bounded call that finishes keeps Rc and both streams' (($r.Rc -eq 3) -and (-not $r.TimedOut) -and (($r.Out -join '') -match 'out') -and (($r.Err -join '') -match 'warn')) "rc=[$($r.Rc)] out=[$($r.Out -join ',')] err=[$($r.Err -join ',')]"
    $psExe = (Get-Process -Id $PID).Path
    $r = Invoke-NativeBounded -FilePath $psExe -ArgumentList @('-NoProfile', '-Command', 'Write-Output "a b"; Write-Output ''q"x''') -TimeoutSeconds 30
    Check 'A11 an argument with spaces and a quote reaches the child intact' (($r.Rc -eq 0) -and (($r.Out -join '|') -eq 'a b|q"x')) "rc=[$($r.Rc)] out=[$($r.Out -join '|')] err=[$($r.Err -join ',')]"
    # The killed command is cmd.exe WAITING ON a powershell child, so only a TREE kill passes: with
    # taskkill /T gone, Kill() takes cmd alone and the marked grandchild survives. A process query
    # that fails is a FAIL here, never "nothing alive". cmd parses its own line (not CRT rules), so
    # the sleeper is passed unquoted and must have NO SPACE in its path: that is Windows
    # PowerShell's System32 path, never $psExe (pwsh 7 lives under 'Program Files', and on the CI
    # runner cmd ran 'C:\Program' and exited 1 -- the test failed for a reason it did not name).
    $sleeper = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if ($sleeper -match '\s' -or -not (Test-Path -LiteralPath $sleeper)) { throw "A11 needs a space-free sleeper exe; got [$sleeper]" }
    $mark = 'a11-' + [guid]::NewGuid().ToString('N')
    $r = Invoke-NativeBounded -FilePath $cmdExe -ArgumentList @('/c', "$sleeper -NoProfile -Command Start-Sleep 60 # $mark") -TimeoutSeconds 3
    Start-Sleep -Milliseconds 500
    $alive = $null
    try { $alive = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like "*$mark*" }) } catch { $alive = $null }
    Check 'A11 a call past its bound is TREE-killed: TimedOut, Rc null, grandchild gone' (($r.TimedOut -eq $true) -and ($null -eq $r.Rc) -and ($null -ne $alive) -and ($alive.Count -eq 0)) "timedout=[$($r.TimedOut)] rc=[$($r.Rc)] alive=[$(if ($null -eq $alive) { 'QUERY FAILED' } else { $alive.Count })]"
    # A descendant that outlives the command and holds stdout: the output it could not read is SAID.
    $r = Invoke-NativeBounded -FilePath $cmdExe -ArgumentList @('/c', "start /b $sleeper -NoProfile -Command Start-Sleep 12 & echo parent-out & exit 0") -TimeoutSeconds 20
    Check 'A11 output held open by a descendant is reported NOT READ, not silently empty' (($r.Err -join ' ') -match 'stdout NOT READ') "rc=[$($r.Rc)] out=[$($r.Out -join ',')] err=[$($r.Err -join ',')]"
    $r = Invoke-NativeBounded -FilePath (Join-Path $env:TEMP 'no-such-native-a11.exe') -TimeoutSeconds 5
    Check 'A11 a command that cannot start is Rc null, not timed out' (($null -eq $r.Rc) -and (-not $r.TimedOut) -and $r.Err.Count -ge 1) "rc=[$($r.Rc)] err=[$($r.Err -join ',')]"

    # A0/A7/A8 run in a CHILD of this same PowerShell edition, because what they prove is an EXIT
    # CODE, and because the negative control's bad shape must not sit in this file's own AST (the
    # scan below would rightly flag it).
    $exe = (Get-Process -Id $PID).Path
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("native-call-lint-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        # A0 NEGATIVE CONTROL: the harness can express the failure. Without it every case here could
        # pass on a host where the bug never existed and prove nothing. A bare `2>$null` call on a
        # command that SUCCEEDS but writes one stderr line: in 5.1 the script dies with exit 1,
        # which is this family's FINDINGS code, before reaching its own `exit 0`.
        $ctl = @(
            "`$ErrorActionPreference = 'Stop'"
            '$null = cmd /c "echo warn 1>&2& exit 0" 2>$null'
            'exit 0'
        ) -join "`r`n"
        [IO.File]::WriteAllText((Join-Path $tmp 'control.ps1'), $ctl, [Text.Encoding]::ASCII)
        $c0 = Invoke-Native { & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $tmp 'control.ps1') }
        if ($ps51) { Check 'A0 control: a bare call with 2>$null under Stop exits 1 on a SUCCESS that wrote stderr' ($c0.Rc -eq 1) "exit=$($c0.Rc)" }
        else { Write-Output "  info  A0 control on this host: the bare call exited $($c0.Rc) (5.1 exits 1)" }

        $probe = @(
            'param([switch]$SelfTest)'
            "`$ErrorActionPreference = 'Stop'"
            "try { . (Join-Path `$PSScriptRoot '_native.ps1'); `$null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine(`"cannot load _native.ps1: `$(`$_.Exception.Message) - nothing was checked`"); exit 2 }"
            'if (-not $SelfTest) { exit 3 }'
            '$r = Invoke-Native { cmd /c "echo w 1>&2& exit 0" }'
            'if ($r.Rc -eq 0) { exit 0 } else { exit 4 }'
        ) -join "`r`n"
        foreach ($case in @(
                @{ dir = 'missing'; helper = $null; want = 2; label = 'A7 helper MISSING: the load line exits 2, not 1' },
                @{ dir = 'broken'; helper = 'function Invoke-Native { param('; want = 2; label = 'A7 helper UNPARSEABLE: the load line exits 2, not 1' },
                @{ dir = 'empty'; helper = '# a truncated copy: parses, defines nothing'; want = 2; label = 'A7 helper PARSES but defines no Invoke-Native: exits 2, not 1' },
                @{ dir = 'good'; helper = 'REAL'; want = 0; label = 'A8 helper present: loads, keeps the caller''s -SelfTest, survives stderr' })) {
            $d = Join-Path $tmp $case.dir
            New-Item -ItemType Directory -Path $d | Out-Null
            [IO.File]::WriteAllText((Join-Path $d 'probe.ps1'), $probe, [Text.Encoding]::ASCII)
            if ($case.helper -eq 'REAL') { Copy-Item (Join-Path $PSScriptRoot $HelperName) (Join-Path $d $HelperName) }
            elseif ($case.helper) { [IO.File]::WriteAllText((Join-Path $d $HelperName), $case.helper, [Text.Encoding]::ASCII) }
            $got = (Invoke-Native { & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $d 'probe.ps1') -SelfTest }).Rc
            Check $case.label ($got -eq $case.want) "exit=$got want=$($case.want)"
        }
    } finally {
        Remove-Item -Recurse -Force -LiteralPath $tmp -ErrorAction SilentlyContinue
    }

    Write-Output '-- B. every rule fires on the bad shape and passes the good one --'
    $load = $CanonicalLoads[0]
    function Has([string[]]$F, [string]$Rule) { return (@($F | Where-Object { $_ -match ": $Rule " }).Count -gt 0) }

    $f = Get-FindingsFromText 'n1.ps1' "`$ErrorActionPreference = 'Stop'`n`$x = git status 2>`$null"
    Check 'B1 N1 fires: 2>$null under Stop' (Has $f 'N1')
    $f = Get-FindingsFromText 'n1b.ps1' "`$ErrorActionPreference = 'Stop'`n`$x = & node a.mjs 2>&1 | Out-String"
    Check 'B1 N1 fires: 2>&1 under Stop' (Has $f 'N1')
    $f = Get-FindingsFromText 'n1c.ps1' "`$ErrorActionPreference = `"Stop`"`n& claude mcp remove x *>`$null"
    Check 'B1 N1 fires: *>$null under Stop (double-quoted Stop)' (Has $f 'N1')
    $f = Get-FindingsFromText 'n1d.ps1' "`$ErrorActionPreference = 'Continue'`n`$x = git status 2>`$null"
    Check 'B1 N1 silent: the same call in a Continue file' (-not (Has $f 'N1'))
    $f = Get-FindingsFromText 'n1e.ps1' "`$ErrorActionPreference = 'Stop'`n$load`n`$x = git status >`$null`n`$y = Invoke-Native { git status }"
    Check 'B1 N1 silent: stdout-only redirect and a helper call' (@($f).Count -eq 0) ($f -join ' / ')
    $f = Get-FindingsFromText 'n1f.ps1' "`$ErrorActionPreference = 'Stop'`n$load`n`$y = Invoke-Native { git status 2>`$null }"
    Check 'B1 N1 fires: a redirect INSIDE the block discards .Err' ((Has $f 'N1') -and (($f -join '') -match 'discards'))
    $f = Get-FindingsFromText 'n1g.ps1' ("`$ErrorActionPreference = 'Stop'`n`$remote = @'`n`$ErrorActionPreference = 'Continue'`ngit fetch 2>`$null`n'@")
    Check 'B1 N1+N2 silent: code inside a here-string is data, not a call' (@($f).Count -eq 0) ($f -join ' / ')
    # The review's three live shapes the first cut could not see (each measured to exit 1 on 5.1).
    $f = Get-FindingsFromText 'n1h.ps1' "`$ErrorActionPreference = 'Stop'`n`$x = (git status) 2>`$null"
    Check 'B1 N1 fires: a redirect on a PARENTHESISED command' (Has $f 'N1') ($f -join ' / ')
    $f = Get-FindingsFromText 'n1i.ps1' "`$ErrorActionPreference = 'Stop'`n`$x = `$(git status) 2>&1"
    Check 'B1 N1 fires: a redirect on a $() subexpression' (Has $f 'N1') ($f -join ' / ')
    $f = Get-FindingsFromText 'n1j.ps1' "`$ErrorActionPreference = [System.Management.Automation.ActionPreference]::Stop`n`$x = git status 2>`$null"
    Check 'B1 N1 fires: Stop set through the ENUM' (Has $f 'N1') ($f -join ' / ')
    $f = Get-FindingsFromText 'n1l.ps1' "`$ErrorActionPreference = [System.Management.Automation.ActionPreference]'Stop'`n`$x = git status 2>`$null"
    Check 'B1 N1 fires: Stop set through a CAST of the string' (Has $f 'N1') ($f -join ' / ')
    $f = Get-FindingsFromText 'n1k.ps1' "`$ErrorActionPreference = 'stop'`n`$x = git status 2>`$null"
    Check 'B1 N1 fires: lower-case stop' (Has $f 'N1') ($f -join ' / ')

    $f = Get-FindingsFromText 'n2.ps1' "`$ErrorActionPreference = 'Stop'`n`$p = `$ErrorActionPreference`ntry { `$ErrorActionPreference = 'Continue'; `$x = git status } finally { `$ErrorActionPreference = `$p }"
    Check 'B2 N2 fires: the save/Continue/restore flip' ((Has $f 'N2') -and @($f | Where-Object { $_ -match ': N2 ' }).Count -eq 2) ($f -join ' / ')
    $f = Get-FindingsFromText 'n2b.ps1' "`$ErrorActionPreference = 'Stop'`nfunction F { `$ErrorActionPreference = 'Stop' }"
    Check 'B2 N2 silent: setting Stop again' (-not (Has $f 'N2'))
    $f = Get-FindingsFromText 'n2c.ps1' "`$ErrorActionPreference = [System.Management.Automation.ActionPreference]::Stop`nfunction F { `$ErrorActionPreference = [System.Management.Automation.ActionPreference]::Continue }"
    Check 'B2 N2 fires: an enum flip in an enum-Stop file, and the enum Stop itself is not one' ((@($f | Where-Object { $_ -match ': N2 ' }).Count -eq 1) -and (($f -join '') -match '::Continue')) ($f -join ' / ')

    $f = Get-FindingsFromText 'n3.ps1' "`$ErrorActionPreference = 'Stop'`n`$r = Invoke-Native { git status }"
    Check 'B3 N3 fires: a call with no load at all' (Has $f 'N3')
    $f = Get-FindingsFromText 'n3b.ps1' "`$ErrorActionPreference = 'Stop'`ntry { . (Join-Path `$PSScriptRoot '_native.ps1') } catch { exit 1 }`n`$r = Invoke-Native { git status }"
    Check 'B3 N3 fires: a load whose catch exits 1, the findings code' (Has $f 'N3')
    $f = Get-FindingsFromText 'n3c.ps1' "`$ErrorActionPreference = 'Stop'`n. (Join-Path `$PSScriptRoot '_native.ps1')`n`$r = Invoke-Native { git status }"
    Check 'B3 N3 fires: an unguarded dot-source' (Has $f 'N3')
    $f = Get-FindingsFromText 'n3d.ps1' "`$ErrorActionPreference = 'Stop'`n`$r = Invoke-Native { git status }`n$load"
    Check 'B3 N3 fires: the load after the first call' ((Has $f 'N3') -and (($f -join '') -match 'AFTER'))
    $f = Get-FindingsFromText 'n3e.ps1' "function Invoke-Native { param(`$b) & `$b }`n`$r = Invoke-Native { git status }"
    Check 'B3 N3 fires: a private copy of Invoke-Native' ((Has $f 'N3') -and (($f -join '') -match 'its own'))
    $f = Get-FindingsFromText 'n3f.ps1' "`$ErrorActionPreference = 'Stop'`n$load`n`$r = Invoke-Native { git -C `$PSScriptRoot status }"
    Check 'B3 N3 silent: the canonical load then a call' (@($f).Count -eq 0) ($f -join ' / ')
    $f = Get-FindingsFromText 'n3g.ps1' "`$ErrorActionPreference = 'Stop'`nif (`$true) { $load }`n`$r = Invoke-Native { git status }"
    Check 'B3 N3 fires: a load nested under an if is not top-level' (Has $f 'N3')
    $f = Get-FindingsFromText 'n3h.ps1' "`$ErrorActionPreference = 'Stop'`ntry { . (Join-Path `$PSScriptRoot '_native.ps1'); `$null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { Write-Error 'no helper'; exit 2 }`n`$r = Invoke-Native { git status }"
    Check 'B3 N3 fires: a catch whose Write-Error terminates before its exit 2' (Has $f 'N3') ($f -join ' / ')
    $f = Get-FindingsFromText 'n3i.ps1' "`$ErrorActionPreference = 'Stop'`ntry { . (Join-Path `$PSScriptRoot '_native.ps1') } catch { [Console]::Error.WriteLine('x'); exit 2 }`n`$r = Invoke-Native { git status }"
    Check 'B3 N3 fires: a load that never asks whether Invoke-Native was defined' (Has $f 'N3') ($f -join ' / ')
    # Round 2's three shapes: each passed the old description of the line and each was MEASURED to
    # exit 1 on some broken helper (typed catch: unparseable; probe in a scriptblock: empty;
    # failing cmdlet in the catch: all three). A pinned line refuses them without naming them.
    $pre = "`$ErrorActionPreference = 'Stop'`n"; $post = "`n`$r = Invoke-Native { git status }"
    foreach ($v in @(
            @{ n = 'a TYPED catch'; t = $load.Replace('} catch {', '} catch [System.Management.Automation.CommandNotFoundException] {') },
            @{ n = 'the probe inside a scriptblock'; t = $load.Replace('$null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop', '$chk = { Get-Command Invoke-Native -ErrorAction Stop }') },
            @{ n = 'a failing cmdlet ahead of the exit 2'; t = $load.Replace('catch { [Console]', 'catch { Get-Content C:/no/such; [Console]') })) {
        if ($v.t -eq $load) { Check "B3 fixture for $($v.n) was built" $false 'the Replace matched nothing'; continue }
        $f = Get-FindingsFromText 'n3v.ps1' ($pre + $v.t + $post)
        Check "B3 N3 fires: $($v.n)" (Has $f 'N3') ($f -join ' / ')
    }
    $f = Get-FindingsFromText 'n3w.ps1' ($pre + $load.Replace('; ', ";`n    ") + $post)
    Check 'B3 N3 silent: the canonical line wrapped over several lines' (@($f).Count -eq 0) ($f -join ' / ')
    $f = Get-FindingsFromText 'n3x.ps1' ($pre + $CanonicalLoads[1] + $post)
    Check 'B3 N3 silent: the one-directory-down form (docker-maint)' (@($f).Count -eq 0) ($f -join ' / ')

    $f = Get-FindingsFromText '_native.ps1' "param([switch]`$SelfTest)`nfunction Invoke-Native { }"
    Check 'B4 N4 fires: a param() block in the helper' ((Has $f 'N4') -and (($f -join '') -match 'param'))
    $f = Get-FindingsFromText '_native.ps1' "`$x = 1`nfunction Invoke-Native { }"
    Check 'B4 N4 fires: top-level code in the helper' ((Has $f 'N4') -and (($f -join '') -match 'top-level'))
    $real = [IO.File]::ReadAllText((Join-Path $PSScriptRoot $HelperName))
    $f = Get-FindingsFromText '_native.ps1' $real
    Check 'B4 N4 silent: the real _native.ps1' (@($f).Count -eq 0) ($f -join ' / ')
    Check 'B4 the helper''s header quotes THE load line this lint enforces' ($real.Contains($CanonicalLoads[0]))
    $f = Get-FindingsFromText '_native.ps1' "function Invoke-Native { }`nfunction scp { & `"`$env:SystemRoot\System32\OpenSSH\scp.exe`" @args }"
    Check 'B4 N4 fires: the helper lost its ssh pin' ((Has $f 'N4') -and (($f -join '') -match 'define ssh')) ($f -join ' / ')
    $f = Get-FindingsFromText '_native.ps1' "function Invoke-Native { }`nfunction ssh { ssh.exe @args }`nfunction scp { & `"`$env:SystemRoot\System32\OpenSSH\scp.exe`" @args }"
    Check 'B4 N4 fires: an ssh function that resolves through PATH is not a pin' ((Has $f 'N4') -and (($f -join '') -match 'define ssh')) ($f -join ' / ')

    $f = Get-FindingsFromText 'n5a.ps1' "`$ErrorActionPreference = 'Continue'`n`$x = ssh -o BatchMode=yes host-a hostname"
    Check 'B5 N5 fires: a bare ssh with no load' (Has $f 'N5') ($f -join ' / ')
    $f = Get-FindingsFromText 'n5b.ps1' "function Remote([string]`$c) { scp -q `$c host-a:C:/x }"
    Check 'B5 N5 fires: a bare scp inside a function body' (Has $f 'N5') ($f -join ' / ')
    $f = Get-FindingsFromText 'n5c.ps1' "`$x = ssh.exe host-b true"
    Check 'B5 N5 fires: ssh.exe by bare name (MSYS ssh.exe under a bash PATH)' (Has $f 'N5') ($f -join ' / ')
    $f = Get-FindingsFromText 'n5c2.ps1' "$load`n`$x = SSH.EXE host-b true"
    Check 'B5 N5 fires: ssh.exe by bare name EVEN WITH the load (the pin is `ssh`, not `ssh.exe`)' (Has $f 'N5') ($f -join ' / ')
    $f = Get-FindingsFromText 'n5d.ps1' "`$x = ssh host-b true`n$load"
    Check 'B5 N5 fires: the load AFTER the first ssh' ((Has $f 'N5') -and (($f -join '') -match 'AFTER')) ($f -join ' / ')
    $f = Get-FindingsFromText 'n5e.ps1' "$load`n`$r = Invoke-Native { ssh -o BatchMode=yes host-a hostname }`nscp -q a host-a:b"
    Check 'B5 N5 silent: the canonical load then ssh and scp' (@($f).Count -eq 0) ($f -join ' / ')
    $f = Get-FindingsFromText 'n5f.ps1' "`$x = & `"`$env:SystemRoot\System32\OpenSSH\ssh.exe`" host-b true`n`$s = @'`nssh host-b true`n'@"
    Check 'B5 N5 silent: a pinned full path, and ssh inside a here-string' (@($f).Count -eq 0) ($f -join ' / ')


    # -LoadLines: a CONSUMER's load line is canonical only when its file names it, and a file that
    # cannot be read or lists nothing is "did not look" (exit 2), never a quiet pass.
    $kitLine = 'try { . (Join-Path $PSScriptRoot ''_kit.ps1''); . (Join-Path $KitRoot ''scripts\_native.ps1''); $null = Get-Command Invoke-Native -CommandType Function -ErrorAction Stop } catch { [Console]::Error.WriteLine("cannot load _native.ps1: $($_.Exception.Message) - nothing was checked"); exit 2 }'
    $f = Get-FindingsFromText 'c1.ps1' "`$ErrorActionPreference = 'Stop'`n$kitLine`n`$r = Invoke-Native { git status }"
    Check 'C1 N3 fires: a consumer line NOT listed is not canonical' (@($f | Where-Object { $_ -match 'N3' }).Count -ge 1) ($f -join ' / ')
    $saved = $CanonicalLoads; $CanonicalLoads = @($CanonicalLoads) + $kitLine
    $f = Get-FindingsFromText 'c2.ps1' "`$ErrorActionPreference = 'Stop'`n$kitLine`n`$r = Invoke-Native { git status }"
    $CanonicalLoads = $saved
    Check 'C2 N3 silent: the same line once -LoadLines lists it' (@($f).Count -eq 0) ($f -join ' / ')
    $ll = Join-Path ([IO.Path]::GetTempPath()) ('ncl-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.txt')
    [IO.File]::WriteAllText($ll, "# only a comment`n`n")
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $rc = (Invoke-Native { & $exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -LoadLines $ll }).Rc
    Check 'C3 a -LoadLines file that lists nothing -> exit 2' ($rc -eq 2) "rc=$rc"
    $rc = (Invoke-Native { & $exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -LoadLines ($ll + '.missing') }).Rc
    Check 'C4 an unreadable -LoadLines file -> exit 2' ($rc -eq 2) "rc=$rc"
    [IO.File]::WriteAllText($ll, "# the consumer's line`n$kitLine`n")
    $rc = (Invoke-Native { & $exe -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -LoadLines $ll }).Rc
    Check 'C5 a -LoadLines file with a line -> the scan runs (exit 0 on this repo)' ($rc -eq 0) "rc=$rc"
    Remove-Item -LiteralPath $ll -Force -ErrorAction SilentlyContinue

    if ($fail -eq 0) { Write-Output 'native-call-lint selftest: OK'; exit 0 }
    Write-Output "native-call-lint selftest: $fail FAILED"
    exit 1
}

# =============================================================================================
# SCAN. The file set comes from git's INDEX, never a filesystem walk: a walk sees a session's
# untracked files that CI never will, and misses nothing CI would see.
$own = Split-Path -Parent $PSScriptRoot
$repo = if ($Root) { (Resolve-Path -LiteralPath $Root).Path } else { $own }
$ls = Invoke-Native { git -C $repo ls-files -- 'scripts/*.ps1' }
$files = @(if ($ls.Rc -eq 0) { $ls.Out | Where-Object { $_ -match '\.ps1$' } })
if ($files.Count -eq 0) {
    [Console]::Error.WriteLine("native-call-lint: git ls-files listed no scripts/*.ps1 under $repo (rc=$($ls.Rc)) - nothing was checked")
    exit 2
}
# The helper must be tracked where it is loaded from: this repo. A consumer's root holds none.
if (-not $Root -and $files -notcontains "scripts/$HelperName") {
    [Console]::Error.WriteLine("native-call-lint: scripts/$HelperName is not tracked - the helper every call site loads does not exist in git")
    exit 2
}

$findings = New-Object System.Collections.Generic.List[string]
$blind = New-Object System.Collections.Generic.List[string]
$callers = 0
foreach ($rel in $files) {
    $full = Join-Path $repo $rel
    if (-not (Test-Path -LiteralPath $full)) { $blind.Add("$rel (tracked but not on disk)"); continue }
    $tok = $null; $err = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($full, [ref]$tok, [ref]$err)
    if ($err -and $err.Count -gt 0) { $blind.Add("$rel (does not parse: $($err[0].Message))"); continue }
    if (@($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-Native' }, $true)).Count -gt 0) { $callers++ }
    foreach ($x in (Get-NativeFindings $rel $ast)) { $findings.Add($x) }
}

foreach ($x in $findings) { Write-Output "  $x" }
if ($blind.Count -gt 0) {
    foreach ($b in $blind) { [Console]::Error.WriteLine("  could not read $b") }
    Write-Output "native-call-lint: $($blind.Count) file(s) NOT checked, $($findings.Count) finding(s) in the rest"
    exit 2
}
if ($findings.Count -gt 0) {
    Write-Output "native-call-lint: $($findings.Count) finding(s) over $($files.Count) tracked .ps1 ($callers load Invoke-Native)"
    exit 1
}
Write-Output "native-call-lint: OK - $($files.Count) tracked .ps1, $callers call Invoke-Native, none redirects stderr under EAP 'Stop'"
exit 0
