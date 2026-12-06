#!/usr/bin/env python3
"""Every register-*.ps1 must describe the task it actually registers.

WHY THIS EXISTS. These registrars are written by copying the nearest existing one, and on
2026-08-28 two of seven still carried a DOM-scan registrar's prose verbatim: a stale-process
registrar and a task-registry registrar both opened with "arm the daily dashboard DOM scan" and
both registered their Windows task with the Description "Runs webapp dom_scan.mjs against the
live dashboard".

The tasks themselves were correct -- each one's -Check compares the real action, so the
registrations worked and drifted from nothing. Only the prose lied. That is easy to wave off and
should not be: the Description is what `Get-ScheduledTask | Format-List` shows an operator at
3am, and the header is what the next person reads before changing the file.

THE RULE HAD TO BE NARROWED ONCE, WHICH IS THE INTERESTING PART. The first version demanded the
Description contain its target's filename. It flagged 6 of 9 files and FOUR were false alarms:
"Collects the fleet inventory each morning" is a perfectly good Description that simply does not
quote a filename, and register-ui-scan-task.ps1 legitimately names dom_scan.mjs because the
script it registers really does run it. A detector that is two-thirds noise gets muted, and a
muted detector is worth nothing -- so the rule below is the narrow one that separates the two
real defects from the four healthy files:

  R1  every filename the Description mentions must actually be reachable from this registrar --
      named in the registrar itself, or in the script it registers. dom_scan.mjs is reachable
      from register-ui-scan-task.ps1 (ui-scan-sweep.ps1 invokes it) and is reachable from
      neither of the two that were lying about it.
  R2  the first header line names the registrar's own filename.
  R3  the file refuses, IN CODE, to run from a worktree -- and uses
      `--path-format=absolute` to do it. Both halves are the rule because both have
      already failed: a guard that lived only in a COMMENT satisfied the first version
      of this check, and the BARE rev-parse comparison (absolute --git-dir against a
      relative --git-common-dir) refused every checkout on earth.
  R4  a task that fires once a day or less carries a LOGON catch-up, and holds its delay
      in $expectedLogonDelay so -Check can verify it. `-LogonType Interactive` cannot run
      unless the operator is logged on at that minute and -StartWhenAvailable does not
      cover a logon condition; four detectors were dark for two days that way. Tasks with
      -RepetitionInterval are exempt -- they get another slot within the hour. Every test
      reads CODE: a comment that merely mentioned -RepetitionInterval used to exempt a daily
      task outright. -Check compares the delay as a DURATION (ToTimeSpan), never a string.
  R5  a task that REPEATS holds its interval in $expectedRepetition, and -Check compares it
      against the live trigger's Repetition.Interval, as a duration. R4's exemption had
      bought both repeating registrars an unverified trigger.
  R6  -Check reads three things that stop a trigger firing: Enabled, EndBoundary and, for a
      repeating task, Repetition.Duration. None of those moves a trigger's kind, count,
      delay or interval, so R4 and R5 passed a trigger unticked or expired in Task
      Scheduler while the task sat Ready. NOT yet read: a future StartBoundary, or a logon
      trigger bound to another user -- see R6 below.
  R7  a -StatusFile the registrar declares is READ by the consumer's status reader (--reader, its
      session brief). _registrar.ps1 claims a reader for every status file, and on 2026-11-01 two had no
      reader: memory-index-status.json (the memsearch index failed three times, seen only by a
      session that happened to open the file) and memory-snapshot-status.json (memory backups).
      A claimed reader is a guard nothing invokes until a rule makes the claim checkable.

R3-R6 EXIST BECAUSE THE GUARD AND THE CATCH-UP REACHED ELEVEN FILES BY SCRIPT, and
nothing required the twelfth to have them. This family is written by copying the nearest
sibling -- see the DOM-scan paste above -- so "all eleven have it today" is not a property
that survives the next copy. A rule is what makes it one.

SCOPE: files that actually register a Windows scheduled task. register-agents.ps1 and
register-hooks.ps1 install Claude charters and hooks, have no task and no Description, and are
not this linter's subject.

THE SCOPE WAS BLIND TWICE OVER, AND BOTH HALVES HID THE SAME FILE. Found 2026-09-20:
scripts/docker-maint/register-task.ps1 registered a live task with no worktree guard, no -Check
and an Interactive token on one monthly 04:00 slot -- the exact R4 failure -- and this linter
reported every registrar clean, because it never read that file:

  1. discovery was `SCRIPTS.glob("register-*.ps1")`, which does not descend into docker-maint/;
  2. scope was "sets $taskName in SINGLE quotes", and that file wrote
     `$taskName = "Docker Disk Compaction"`, so even inside the glob it would have been ruled
     out of scope and audited as nothing.

Each was sufficient alone, so fixing one would have changed nothing visible. Meanwhile
task-registry-audit.ps1, one directory over, was asking the same question -- "which files are
registrars?" -- with a RECURSIVE walk and BOTH quote styles, and correctly counted that file as
the registrar of a live task. Two tools, two answers, and the narrower one was the gate.

Whether that R4 shape had bitten, at its real strength: the LIVE task was registered 2026-08-06
to fire on the 1st (the tracked registrar now fires daily behind a month gate, and takes over
only once re-run elevated), so it has had exactly ONE scheduled slot in its life, 2026-09-01 04:00, and
compact.log shows that one ran. That is one observation, and nothing else can say more: the
TaskScheduler/Operational event log is disabled on this workstation, and NumberOfMissedRuns
counts a slot missed while the MACHINE was unavailable -- it cannot see one skipped for an unmet
logon, which is the failure R4 is about.

So now: discovery is `git ls-files` under scripts/ at any depth (never a filesystem walk -- a
walk sees untracked files CI never will), $taskName is read in either quote style, and scope
reads the ACT, not the convention -- a file whose code calls Register-ScheduledTask or
`schtasks /Create` but sets no $taskName this linter can read is a FINDING, not out of scope.
A scope test that fails open is the one gate here that can hide a file without saying so.
The file itself was brought into R1-R5 in the same change, with its payload moved into the
repo: widening first would have turned this linter red, and a compliant registrar pointing at
an untracked payload would have been merged and never live.

READING THE ACT STOPS AT THE FILE NAME, AND THAT GAP IS NAMED, NOT CLOSED. Discovery still selects
`register-*.ps1`, so a task registered from a file outside that family is never read, while
task-registry-audit.ps1 counts `*install*.ps1` as registrars. Two tools, two answers, one
directory apart -- the same shape as the hole above, one family wider. (The file that showed it,
a GPU-exporter installer, moved to its owner repository 2026-11-30; the gap stays named because the rule that let it through is unchanged.)

DELEGATION (2026-09-25). The eleven scripts/register-*-task.ps1 were ~75% one copied body, and
R3-R6 existed to catch the copy that missed a lesson. That body is now scripts/_registrar.ps1
(Invoke-TaskRegistrar), and a registrar that dot-sources it AND calls it, both in code, is
audited in two places: the file itself for R1, R2, the one schedule choice R4/R5 turn on
(-LogonDelay, -Repetition, or both) and the -Check:$Check / -Remove:$Remove forwarding
without which the helper's proven -Check is never reached, and _registrar.ps1 ONCE for R3-R6, each half where
it lives (audit_helper). A file that only mentions the helper, or loads it without calling it,
is not delegating and still answers R3-R6 inline -- which is how docker-maint/register-task.ps1,
a different shape (elevated, -Force, its own -Check), stays audited as before. A delegating
registrar with an unreadable helper is BLIND, exit 2: its R3-R6 were not looked at.

VALUES ROWS (2026-12-06, K4b). The 31 delegating scripts/register-<x>-task.ps1 were one load line
and one Invoke-TaskRegistrar call each, and they are gone: each is a row of scripts/tasks.json,
registered by mcp-kit's register-tasks.ps1 (scripts/tasks.ps1 resolves the pinned kit). The rules
did not go with them -- a row is audited as a delegating registrar was (audit_row): R1 over its
description against the row's own values and the script it runs, its schedule choice
(logon_delay and/or repetition), R7 over status_file and R8 over a .ps1 payload. R2 has no
subject (a row has no header) and the -Check/-Remove forwarding is register-tasks.ps1's, proven by
its own selftest. R3-R6 are still _registrar.ps1's, read once (audit_helper). A tracked
tasks.json that does not parse is BLIND, exit 2, never zero rows.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import pathlib
import re
import subprocess
import sys

#: this kit's scripts/: _registrar.ps1, the body every delegating registrar and every values row runs
KIT_SCRIPTS = pathlib.Path(__file__).resolve().parent


def _helper_path() -> pathlib.Path:
    """_registrar.ps1 beside this file: the linter and the body it audits ship in one kit release."""
    return KIT_SCRIPTS / HELPER

LAUNCHER = "run-hidden.vbs"

REGISTRAR_GLOB = "register-*.ps1"

# The shared body a registrar may DELEGATE to instead of carrying R3-R6 inline. See DELEGATION.
HELPER = "_registrar.ps1"
HELPER_FN = "Invoke-TaskRegistrar"
#: the kit's _registrar.ps1 loaded: `_kit.ps1 -Load ... _registrar.ps1` (the one-line form, 12-06) or a
#: direct dot-source from $McpKitScripts
_HELPER_LOAD_RE = re.compile(r"\.\s*\(\s*Join-Path\s+\$McpKitScripts\s+'_registrar\.ps1'\s*\)"
                             r"|'_kit\.ps1'\s*\)\s*-Load\s+[\w.,\s]*\b_registrar\.ps1\b", re.I)

TASKNAME_RE = re.compile(r"""^\s*\$taskName\s*=\s*(['"])([^'"]+)\1""", re.M)
# The act of registering, read from CODE. Either form makes a file this linter's subject whatever
# its variable is called.
REGISTERS_RE = re.compile(r"(?i)\bRegister-ScheduledTask\b|\bschtasks(?:\.exe)?\s+/Create\b")
TARGET_RE = re.compile(r"Join-Path\s+\$repoRoot\s+'scripts\\([^']+)'")
DESC_RE = re.compile(r"-Description\s+'([^']*)'")
# Filenames a Description might name. Deliberately only these extensions: they are the executable
# things in this estate, and a bare word like "fleet" is not a claim about a file.
FILEREF_RE = re.compile(r"[A-Za-z0-9_.-]+\.(?:ps1|mjs|py|sh|vbs)")


def _code_only(text: str, trailing: bool = True) -> str:
    """Drop PowerShell comments. Prose must not vouch for prose -- see R1's note.

    THREE KINDS OF COMMENT, all removed, and each was once a way for prose to satisfy a rule.
    Whole comment lines, from the start. Then:

    BLOCK COMMENTS FIRST. `<# ... #>` spans lines none of which need start with `#`, so a
    line-based filter passed their contents through as code: `$expectedRepetition = 'PT1H'`
    inside one satisfied R5, and the same hole reached R1, R3 and R4. Found by a mutant that
    could not be killed -- reading `text` or `code` made no difference to `_assigns`, which is
    what showed the two were not as different as the name promised. No registrar uses `<#` in a
    string (checked 2026-09-21), so the non-greedy strip cannot eat real code here.

    AND TRAILING COMMENTS, quote-aware. Whole-line stripping left `$expectedRepetition = 'PT1H'
    # compared against Repetition.Interval` satisfying R5 with no comparison anywhere, and the same
    shape for both halves of R4: the cheapest way to silence a finding was to explain it away on
    the line itself. A `#` ends the code only outside quotes and at a token start, which is where
    PowerShell itself starts a comment -- `a#b` is an argument, not a comment. Here-string bodies
    are tokenised line by line too; that can only DROP text from R1's reachable corpus (a false
    finding, never a hidden one), and the live lint over every registrar stays clean.

    `trailing=False` IS FOR THE SCOPE TEST, and only for it. For R1-R6, cutting too much is the
    loud direction: a rule's token goes missing and the rule fires. For the scope test it is
    the SILENT one: a file whose `Register-ScheduledTask` sat after a mis-tokenised `#` dropped
    out of scope and was audited as nothing, which is the very defect #148 closed. So scope reads
    whole-line and block comments out, and keeps every character a trailing cut might lose.
    """
    text = re.sub(r"<#.*?#>", "", text, flags=re.S)
    lines = (ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
    if trailing:
        lines = (_strip_trailing_comment(ln) for ln in lines)
    return "\n".join(lines)


#: Characters that END a token, after which a `#` starts a comment even with no space before it.
_TOKEN_END = set(" \t;|,(){}[]=\'\"")


def _strip_trailing_comment(ln: str) -> str:
    """Cut `ln` where PowerShell's own tokenizer would start a comment.

    MEASURED AGAINST THE PS 5.1 PARSER, not guessed. The first version cut only after a space,
    tab or `;`, and the parser disagreed on every glued form: `'PT1H'# c`, `1# c`, `$x# c`,
    `)# c`, `}# c`, `"a"# c`, `|# c` and `,# c` are all comments, so each kept its prose as
    "code" and satisfied R3, R4 or R5. The one place `#` does NOT start a comment is inside a
    BAREWORD argument -- `a#b` -- so the rule is: outside quotes, a `#` is a comment unless the
    token it sits in is a bareword. A token beginning `$`/`@` (a variable) or made of digits is
    not a bareword. A backtick escapes the next character outside quotes as well as inside
    `"..."`; ignoring that opened a false quote and kept a real comment.

    WHAT IT DOES NOT MODEL, measured against the same parser (round 5, 60 edge lines). It has no
    notion of expression vs command mode, so a `#` glued after member access (`$a[0].Count#`), a
    static member (`[DateTime]::Now#`), an operator (`-eq#`, `+#`), a suffixed or signed number
    (`1kb#`, `-1#`) or `&#` is KEPT as code where PowerShell reads a comment -- a gap this family
    has never written and a reviewer can see. In the other direction it CUTS a few argument-mode
    forms PowerShell keeps (`Foo $x#y`), which only errs toward a false finding. Exact on 24 of the
    26 real files the linter reads; the other 2 differ inside remote here-string bodies.
    """
    quote = None
    i = 0
    while i < len(ln):
        c = ln[i]
        if quote:
            if quote == '"' and c == "`":
                i += 2
                continue
            if c == quote:
                quote = None
        elif c == "`":
            i += 2
            continue
        elif c in ("'", '"'):
            quote = c
        elif c == "#":
            j = i
            while j > 0 and ln[j - 1] not in _TOKEN_END:
                j -= 1
            tok = ln[j:i]
            if not tok or tok[0] in "$@" or tok.replace(".", "").isdigit():
                return ln[:i].rstrip()
        i += 1
    return ln


def _assigns(var: str) -> re.Pattern[str]:
    """`$var = ...` as a STATEMENT -- an assignment, not a mention and not a comparison.

    Case-INSENSITIVE, because PowerShell variables are: `$ExpectedLogonDelay` is the same
    variable, and matching it case-sensitively reported a correct registrar as unverifiable.
    """
    return re.compile(r"^\s*\$" + re.escape(var) + r"\s*=", re.M | re.I)


# EVERY REAL WAY THIS FAMILY COULD CREATE A LOGON TRIGGER, case-insensitive as PowerShell and
# schtasks both are. `-AtLogOn` alone rejected `-AtLogon` (the same parameter), `schtasks /SC
# ONLOGON`, a task-XML <LogonTrigger>, and a CIM-built trigger. NOT the bare class name
# MSFT_TaskLogonTrigger: that is the token -Check COMPARES against, and accepting it as proof of
# creation would let the verification line vouch for a trigger nothing creates -- and not a
# `Get-CimClass` LOOKUP of it either, which is the bare class name one cmdlet wider.
#
# Each form is anchored to the COMMAND that takes it, so a message string that merely names the
# parameter -- `Write-Output "expected: 1 daily + 1 -AtLogOn trigger"` -- creates nothing and
# counts for nothing. The task XML is the one form that is inherently a string.
_LOGON_CREATE_RE = re.compile(
    r"New-ScheduledTaskTrigger\b[^\n]*-AtLogOn\b|schtasks(?:\.exe)?\b[^\n]*/SC\s+ONLOGON\b"
    r"|<LogonTrigger\b"
    r"|New-CimInstance\b[^\n]*MSFT_TaskLogonTrigger", re.I)
# How -Check finds the catch-up: a COMPARISON against the trigger class, not a mention of it.
_LOGON_CHECK_RE = re.compile(r"CimClassName\s+-eq\s+['\"]MSFT_TaskLogonTrigger['\"]", re.I)


def _want_re(var: str) -> re.Pattern[str]:
    """`$V = [System.Xml.XmlConvert]::ToTimeSpan($var)` as a STATEMENT: the wanted duration."""
    return re.compile(r"^\s*\$(\w+)\s*=\s*\[System\.Xml\.XmlConvert\]::ToTimeSpan\(\s*\$"
                      + re.escape(var) + r"\s*\)", re.I | re.M)


def _compares_duration(code: str, var: str, live: str) -> bool:
    """-Check converts the LIVE trigger's `live` property and compares it with the wanted duration.

    R4 and R5 share this. A DURATION, not a string. R5's interval is handed to
    New-ScheduledTaskTrigger as a TimeSpan and re-spelled canonically ('PT60M' reads back PT1H,
    measured in memory), so a string comparison would be red forever the moment the literal was
    written any other way. R4's delay is assigned as a string and kept verbatim in memory; whether
    the service re-spells it on store is UNMEASURED (it takes a registration), and a duration
    comparison is right either way, so it does not need to be known. Three things must hold, and
    each was once the only thing a rule asked for:

      * the wanted value is ASSIGNED as a statement -- `Write-Output '$w = ...ToTimeSpan(...)'`
        is a string, not an assignment;
      * the converted operand reads `live` INSIDE the ToTimeSpan call. Any ToTimeSpan used to do,
        so `ToTimeSpan($expectedRepetition) -eq $_want` -- the constant compared to itself, true
        on every task whatever the trigger holds -- satisfied the rule it was meant to fail;
      * the operator is a comparison against that variable, not any use of it: `if ($null -eq
        $_want)`, the null guard PSScriptAnalyzer recommends, satisfied R5 with the real
        comparison deleted (round 5).

    Reading the live property through a local (`$_iv = [string]$_.Repetition.Interval`) cannot be
    told from reading the constant through one, so both registrar families read it inline.
    -eq or -ne: a daily -Check tests for drift (`-ne`), a repeating one filters for a match (`-eq`).
    """
    want = _want_re(var).search(code)
    return want is not None and re.search(
        r"ToTimeSpan\([^)]*" + live + r"\s*\)\s+-(?:eq|ne)\s+\$" + re.escape(want.group(1)) + r"\b",
        code, re.I) is not None


# R6's filter: `$V = @($existing.Triggers | Where-Object { ... })`, whose BODY holds the state
# comparisons and whose COUNT decides the verdict. The body ends at the first `})`, which no
# registrar's filter contains.
_TRIGGER_FILTER_RE = re.compile(
    r"^\s*\$(\w+)\s*=\s*@\(\s*\$existing\.Triggers\s*\|\s*Where-Object\s*\{(.*?)\}\s*\)",
    re.I | re.M | re.S)
# Each reads `$_`, the trigger the filter is visiting -- `$_catch[0].Enabled` inside the filter
# asks about one trigger N times (reviewer, round 1).
# -ne $true, NOT -eq $false: the second reads an Enabled that did not come back at all ($null) as
# a trigger that is on -- an absent value vouching for a working one.
_ENABLED_OFF_RE = re.compile(r"\$_\.Enabled\s+-ne\s+\$true\b", re.I)
# [string] IS REQUIRED, and it is the opposite hazard: an unset EndBoundary or Duration reads back
# $null, not '', and `$null -ne ''` is True -- so the uncast form, the natural one to write, fires
# on EVERY healthy trigger. Measured on the live tasks: all 22 read back $null, and doc-rot's real
# -Check with only the cast removed said DISABLED OR EXPIRE about a task with nothing wrong. A
# finding that is always present carries no information, and this rule used to accept it.
_ENDS_RE = re.compile(r"\[string\]\s*\$_\.EndBoundary\s+-ne\s+(?:''|\"\")", re.I)
_DURATION_RE = re.compile(r"\[string\]\s*\$_\.Repetition\.Duration\s+-ne\s+(?:''|\"\")", re.I)


def _checks_trigger_state(code: str, repeating: bool) -> bool:
    """-Check filters the live triggers for one that cannot fire, and fails on any it finds."""
    for m in _TRIGGER_FILTER_RE.finditer(code):
        body = m.group(2)
        if not (_ENABLED_OFF_RE.search(body) and _ENDS_RE.search(body)):
            continue
        # Any ONE bad field stops a trigger firing, so the tests are joined by -or. An `-and`
        # passes a trigger that is disabled but has no end date -- the one silent way to break
        # this filter that keeps every token the rule reads (reviewer, round 1).
        if re.search(r"-and\b", body, re.I):
            continue
        if repeating and not _DURATION_RE.search(body):
            continue
        if re.search(r"\$" + re.escape(m.group(1)) + r"\.Count\s+-(?:ne|gt)\s+0\b", code, re.I):
            return True
    return False


def _delegated_call(code: str) -> str | None:
    """The Invoke-TaskRegistrar call, with its backtick continuations, if `code` DELEGATES.

    Both halves are required and both are read from CODE: the dot-source of _registrar.ps1 and
    the call. A call with no load dies at runtime ("not recognized") and a load with no call
    registers nothing, so either alone is NOT delegation -- the file falls back to R3-R6 inline,
    where it fails loudly. A comment naming the helper cannot switch the inline rules off.
    """
    if not _HELPER_LOAD_RE.search(code):
        return None
    lines = code.splitlines()
    for i, ln in enumerate(lines):
        if re.match(r"\s*" + HELPER_FN + r"\b", ln, re.I):
            call = [ln]
            while call[-1].rstrip().endswith("`") and i + len(call) < len(lines):
                call.append(lines[i + len(call)])
            return "\n".join(call)
    return None


def _audit_delegation(name: str, call: str) -> list[str]:
    """A delegating registrar picks a schedule: -LogonDelay (R4), -Repetition (R5), or BOTH.

    That choice is the only part of R4/R5 that still lives in the registrar; the triggers it
    creates and the -Check that verifies them are _registrar.ps1's, audited by audit_helper.
    Neither is a binding error at runtime too (no default parameter set), but a registrar that
    has never been run would carry it silently -- this is what says so before it merges.

    BOTH was a finding until 2026-11-14 and is a schedule now: a repeating task that ALSO runs at
    logon (checkout-sync, which has to move the code before the daily detectors' logon catch-ups
    run it). The helper's combined -Check reads both halves; audit_helper holds it to that.
    """
    problems: list[str] = []
    daily = re.search(r"(?<![\w-])-LogonDelay\b", call, re.I) is not None
    repeats = re.search(r"(?<![\w-])-Repetition\b", call, re.I) is not None
    if not daily and not repeats:
        problems.append(f"{name}: delegates to {HELPER} but passes neither "
                        f"of -LogonDelay and -Repetition -- a task that fires once a day or less "
                        f"needs -LogonDelay (the R4 logon catch-up), a repeating one needs "
                        f"-Repetition (R5).")
    # The helper's -Check is proven by audit_helper, but only a FORWARDED switch reaches it. A
    # call that drops `-Check:$Check` turns `register-x.ps1 -Check` -- which operators run as
    # read-only -- into a live re-registration that prints "updated" and exits 0; a dropped
    # `-Remove:$Remove` re-registers what it was asked to delete (reviewer, PR #163).
    for switch in ("Check", "Remove"):
        if not re.search(r"(?<![\w-])-" + switch + r":\s*\$" + switch + r"\b", call, re.I):
            problems.append(f"{name}: delegates to {HELPER} but does not forward -{switch}:${switch}"
                            f" -- `{name} -{switch}` would run the WRITE path instead.")
    return problems


def _function_body(code: str, fn: str) -> str | None:
    """The text of PowerShell `function <fn> {` up to the next top-level function, or None."""
    m = re.search(r"^function\s+" + re.escape(fn) + r"\s*\{", code, re.I | re.M)
    if not m:
        return None
    nxt = re.search(r"^function\s", code[m.end():], re.I | re.M)
    return code[m.end():m.end() + nxt.start()] if nxt else code[m.end():]


def audit_helper(text: str) -> list[str]:
    """R3-R6 over the shared body every delegating registrar runs. Read ONCE, not per registrar.

    Each half is audited where it lives, so neither can vouch for the other: the daily half
    (Assert-TaskCatchUp, plus the trigger creation in the entry point) must satisfy R4 and R6
    as a daily registrar would, and the repeating half (Assert-TaskRepetition) R5 and R6 with
    the Duration term. And the entry point must CALL both -- a -Check function nothing invokes
    is a guard that exists where it cannot fire.
    """
    code = _code_only(text)
    problems = _rule_r3(HELPER, code)
    entry = _function_body(code, HELPER_FN)
    catch_up = _function_body(code, "Assert-TaskCatchUp")
    repeat = _function_body(code, "Assert-TaskRepetition")
    for fn, body in ((HELPER_FN, entry), ("Assert-TaskCatchUp", catch_up),
                     ("Assert-TaskRepetition", repeat)):
        if body is None:
            problems.append(f"{HELPER}: defines no function {fn} -- the registrars that delegate "
                            f"to it would fail at runtime, and R4-R6 have nothing to read")
    if entry is None or catch_up is None or repeat is None:
        return problems
    for fn in ("Assert-TaskCatchUp", "Assert-TaskRepetition"):
        if not re.search(r"^\s*" + fn + r"\b", entry, re.I | re.M):
            problems.append(f"{HELPER}: {HELPER_FN} never calls {fn} -- its -Check is defined "
                            f"and invoked by nothing, so every task it verifies reads as current")
    if not re.search(r"-RepetitionInterval\b", entry, re.I):
        problems.append(f"{HELPER}: {HELPER_FN} never creates a -RepetitionInterval trigger -- "
                        f"a -Repetition registrar would register something else")
    # A registrar may pass BOTH schedules (see _audit_delegation), and then the logon trigger is
    # half the schedule: the combined -Check must read it, or "registered and current" would
    # certify a repeating task whose logon run was unticked, expired or never created.
    if not re.search(r"^\s*Assert-TaskCatchUp\s+\$existing\s+\$taskName\s+\$LogonDelay\s+'repeating'",
                     entry, re.I | re.M):
        problems.append(f"{HELPER}: {HELPER_FN} never calls Assert-TaskCatchUp with kind 'repeating' "
                        f"-- a registrar passing -Repetition AND -LogonDelay would have its logon "
                        f"trigger verified by nothing")
    problems += _rules_r4_r6(f"{HELPER} (Assert-TaskCatchUp)", catch_up + "\n" + entry, False)
    problems += _rules_r4_r6(f"{HELPER} (Assert-TaskRepetition)", repeat, True)
    return problems


def _rule_r3(name: str, code: str) -> list[str]:
    """R3 over `code` -- comment-free text, from a registrar or from the shared body."""
    problems: list[str] = []
    # R3 -- A REGISTRAR MUST REFUSE TO RUN FROM A WORKTREE.
    #
    # Every path a registrar writes into a task comes from $PSScriptRoot, so one run out of a
    # session worktree registers a task pointing at a directory that is deleted when the session
    # ends. It then fails silently and reads on the brief as a DARK detector, not a broken
    # registration. Done for real to a daily detector on 2026-09-20, by the very change that
    # was fixing dark detectors.
    #
    # The guard was applied to eleven files BY SCRIPT and nothing required the twelfth to have
    # it. This family is documented to be written by copying the nearest sibling -- the same way
    # two of seven once carried the DOM-scan registrar's prose verbatim -- so "everyone has it
    # today" is not a property that survives the next copy. This rule is what makes it one.
    # READ CODE, NOT COMMENTS -- and this rule shipped doing the opposite. It grepped the
    # whole file, so the guard's own EXPLANATION satisfied it: deleting all five code
    # lines and leaving the comment block returned a clean verdict on every one of the 11.
    # R1 above was hardened against exactly this and carries a selftest for it; R3 was
    # written days later and did not inherit it. The PR that fixed the guard then ADDED a
    # third literal to the comments, widening the hole it could not see.
    #
    # AND IT PINS THE ABSOLUTE FORM. `rev-parse --git-dir` from a subdirectory answers
    # absolute while `--git-common-dir` answers relative, so the bare comparison differs in
    # a HEALTHY checkout and refuses everywhere -- which is how it shipped. Requiring
    # --path-format=absolute is what stops that exact revert landing again unnoticed.
    if "--git-common-dir" not in code:
        problems.append(
            f"{name}: no worktree guard IN CODE -- a registrar run from a worktree bakes a path "
            f"that disappears with the session. Compare `git rev-parse --git-dir` against "
            f"`--git-common-dir`; they differ in a linked worktree and match in a checkout.")
    elif "--path-format=absolute" not in code:
        problems.append(
            f"{name}: worktree guard compares the BARE rev-parse output -- from a subdirectory "
            f"git answers --git-dir absolute and --git-common-dir relative, so they differ in "
            f"a healthy checkout and the guard refuses everywhere. Use --path-format=absolute.")
    return problems


def _rules_r4_r6(name: str, code: str, repeating: bool) -> list[str]:
    """R4-R6 over `code`. `repeating` decides whether R4 (catch-up) or R5 (interval) applies."""
    problems: list[str] = []
    # R4 -- A TASK THAT FIRES ONCE A DAY OR LESS MUST CARRY A LOGON CATCH-UP, AND -Check MUST
    # VERIFY IT.
    #
    # `-LogonType Interactive` cannot run unless the operator is logged on at that minute, and
    # `-StartWhenAvailable` does not rescue it: missed-run catch-up applies to an unavailable
    # MACHINE, never to an unmet LOGON condition. Measured 2026-09-20 -- every task scheduled
    # 07:40-08:15 had been dark since 09-18 while every one at 08:30+ had run.
    #
    # The SECOND half is what review caught: -Check compared only the action, and a trigger-only
    # rollout does not change the action, so four live tasks reported "registered and current"
    # while carrying a single trigger. A check blind to the payload certifies a rollout it
    # cannot see.
    #
    # Repeating triggers are exempt: a task with -RepetitionInterval gets another slot within the
    # hour, so missing one costs nothing.
    #
    # EVERY TEST HERE READS CODE, and the exemption most of all. They read the raw file, so a
    # daily task that merely MENTIONED `-RepetitionInterval` in a comment ("unlike the repeating
    # siblings") was exempted outright, and a comment naming the logon trigger satisfied the
    # catch-up test -- R3's prose-vouching-for-code defect, one rule down. The tokens are the
    # ones that DO something: `-AtLogOn` creates the catch-up; `MSFT_TaskLogonTrigger` is how
    # -Check finds it; an ASSIGNED `$expectedLogonDelay` is what -Check compares it to.
    #
    # AND IT COMPARES A DURATION, the way R5 always required. This rule used to demand the
    # STRING form -- `.Delay -ne $expectedLogonDelay` -- so it enforced the very comparison that
    # would read a correct task as drifted the day a literal was spelled 'PT60M' against a stored
    # PT1H. Measured 2026-09-21 by re-spelling each live delay in memory: all ten daily -Checks
    # said DRIFTED about a delay that had not changed.
    if not repeating:
        if not _LOGON_CREATE_RE.search(code):
            problems.append(
                f"{name}: fires at most once a day and has no logon catch-up -- it goes dark "
                f"whenever its slot falls before the operator logs on, and nothing repeats to "
                f"cover it. Add an -AtLogOn trigger beside the scheduled one.")
        elif (not _assigns("expectedLogonDelay").search(code) or not _LOGON_CHECK_RE.search(code)
              or not _compares_duration(code, "expectedLogonDelay", r"\.Delay")):
            problems.append(
                f"{name}: has a logon catch-up that -Check cannot verify -- hold the delay in "
                f"$expectedLogonDelay, assign $V = [System.Xml.XmlConvert]::ToTimeSpan("
                f"$expectedLogonDelay), and compare ToTimeSpan(<the live trigger's .Delay>) "
                f"against $V. Without it -Check reports a task that never received the trigger "
                f"as current; compared as a STRING it can report a correct one as drifted forever.")

    # R5 -- A REPEATING TASK HOLDS ITS INTERVAL IN $expectedRepetition AND -Check READS IT.
    #
    # R4's exemption bought the two repeating registrars an UNVERIFIED trigger: -Check compared
    # the action and the state and nothing else, so an interval hand-edited in Task Scheduler, or
    # a repetition dropped altogether, printed "registered and current". Both were fixed by hand
    # on 2026-09-21 -- and this docstring's own argument is that "all of them have it today" is
    # not a property that survives the next copy. A rule is what makes it one.
    #
    # The comparison is _compares_duration's, shared with R4; its docstring has the three ways a
    # weaker version of this test passed a -Check that compared nothing.
    if repeating and (not _assigns("expectedRepetition").search(code)
                      or not _compares_duration(code, "expectedRepetition", r"Repetition\.Interval")):
        problems.append(
            f"{name}: repeats, but -Check cannot verify the interval -- hold it in "
            f"$expectedRepetition and compare it against the live trigger's Repetition.Interval, "
            f"or a drifted or dropped repetition reads as current.")

    # R6 -- -Check MUST ASK WHETHER A TRIGGER CAN FIRE, NOT ONLY WHAT IT IS.
    #
    # R4 and R5 verify a trigger's kind, count, delay and interval, and none of those change when
    # a trigger is unticked in Task Scheduler (Enabled) or given an end date (Expire), or when a
    # repetition is given a Duration. The task stays Ready, so all twelve -Checks printed
    # "registered and current" for a task that would never run again: measured 2026-09-21 by
    # mutating each live task object in memory. The healthy shape was measured on the same
    # objects -- all 22 triggers Enabled, none with an EndBoundary, both repetitions with no
    # Duration (indefinite) -- and no registrar sets any of the three, so the rule rejects the
    # bad values rather than pinning a good one.
    #
    # THOSE THREE ARE NOT THE ONLY WAYS A TRIGGER STOPS FIRING, and this rule does not claim
    # they are. Two more are read by NOTHING yet: a StartBoundary pushed into the future (the
    # GUI's "Activate"; a daily trigger always carries one, up to a day ahead on a fresh
    # registration, so the rule would be "more than a day ahead", not "any"), and a logon
    # trigger bound to another account's UserId, which never fires for the operator. Both
    # found by review, the first measured in memory: a 2027 start read "registered and current".
    #
    # Duration is asked of REPEATING registrars only: a daily trigger has no repetition for a
    # Duration to end, and asking would send a rule a daily file can only satisfy with dead code.
    if not _checks_trigger_state(code, repeating):
        extra = " -or [string]$_.Repetition.Duration -ne ''" if repeating else ""
        problems.append(
            f"{name}: -Check never asks whether a trigger can FIRE -- assign "
            f"$V = @($existing.Triggers | Where-Object {{ $_.Enabled -ne $true -or "
            f"[string]$_.EndBoundary -ne ''{extra} }}) and fail when $V.Count -ne 0, or a trigger "
            f"disabled or expired in Task Scheduler reads as current while the task sits Ready.")
    return problems


def audit_text(name: str, text: str, resolve=None) -> list[str]:
    """Return problems for one registrar.

    `resolve(basename) -> str | None` reads a sibling script's text so R1 can tell whether a
    filename the Description mentions is reachable through the script being registered. The
    selftest passes its own resolver, so this stays pure and testable.
    """
    problems: list[str] = []

    if not TASKNAME_RE.search(text):
        if REGISTERS_RE.search(_code_only(text, trailing=False)):
            # FAIL CLOSED. This used to be a silent `return []`, and it is how a live registrar
            # went unread -- see SCOPE above.
            return [f"{name}: registers a scheduled task but sets no $taskName this linter can "
                    f"read -- R1-R6 cannot be checked, so it would read as clean. Assign "
                    f"$taskName = '<name>' at the top of a line, as every sibling does."]
        return []  # not a scheduled-task registrar; see SCOPE above

    targets = [t for t in TARGET_RE.findall(text) if not t.endswith(LAUNCHER)]
    if not targets:
        return [f"{name}: sets $taskName but has no Join-Path target -- cannot tell what it runs"]
    target = targets[0]

    m = DESC_RE.search(text)
    if not m:
        problems.append(f"{name}: registers '{target}' with no -Description; the task registry "
                        f"shows an operator a blank")
    else:
        desc = m.group(1)
        # REACHABILITY MEANS CODE, AND MUST EXCLUDE THE DESCRIPTION ITSELF. Two ways this rule
        # was inert before, each found by testing it rather than reading it:
        #   1. Searching the whole file matched the Description line itself, so every claim was
        #      its own evidence and the rule could never fire.
        #   2. Searching COMMENTS let prose vouch for prose. The corrective note added to
        #      the stale-process registrar -- "previously described the webapp's dom_scan.mjs" --
        #      was enough to suppress the finding on a file deliberately mutated back to the
        #      original defect. An honest comment silenced the check.
        # Only a non-comment line, in the registrar or in the script it registers, counts as
        # this registrar genuinely reaching that tool.
        reachable = _code_only(text[:m.start()] + text[m.end():])
        if resolve is not None:
            extra = resolve(target)
            if extra:
                reachable = reachable + "\n" + _code_only(extra)
        for ref in sorted(set(FILEREF_RE.findall(desc))):
            if ref not in reachable:
                problems.append(
                    f"{name}: registers '{target}' but its Description names '{ref}', which "
                    f"neither this file nor '{target}' references")

    # WITHOUT THE DESCRIPTION, as R1 already reads it. The -Description string is prose inside a
    # code line, so "Runs x daily plus an -AtLogOn catch-up" satisfied R4 with the trigger line
    # deleted. The Description is what an operator READS; it is never what the task DOES.
    code = _code_only(text[:m.start()] + text[m.end():] if m else text)
    call = _delegated_call(code)
    if call is not None:
        # R3-R6 live in _registrar.ps1 and are audited there, once (audit_helper).
        problems.extend(_audit_delegation(name, call))
    else:
        problems.extend(_rule_r3(name, code))
        repeating = re.search(r"-RepetitionInterval\b", code, re.I) is not None
        problems.extend(_rules_r4_r6(name, code, repeating))

    problems.extend(audit_interpreter(name, text, target, resolve(target) if resolve is not None else None))

    # `name` is the path under scripts/ now that discovery recurses; the header names the FILE.
    first = text.splitlines()[0] if text.splitlines() else ""
    if pathlib.PurePosixPath(name).name not in first:
        problems.append(f"{name}: first header line does not name this file: \"{first[:80]}\"")

    return problems


#: R8 -- THE INTERPRETER A TASK RUNS IS THE LOCKED ONE (2026-12-04). The detectors ran on the
#: workstation's shared system Python, rebuilt by hand from an unlocked file: 12 packages off
#: scripts/uv.lock when measured. _pyshim.ps1's Get-/Resolve-LockedPython hand out scripts/.venv
#: (checkout-sync syncs it hourly with `uv sync --locked`); a shim that resolves `python` itself
#: runs whatever PATH holds. The day the venv landed, a new shim (token-usage-audit's, since folded into mcp-kit run-python-task.ps1) arrived
#: with its own `Get-Command python.exe` -- the copy this rule exists to catch.
#: `# pyshim-exempt: <why>` in the script waives it (a stdlib-only step that must run BEFORE any venv
#: exists, e.g. checkout-sync -- the venv's own builder).
#: And through Invoke-LockedPython, never `& $py` (2026-12-05): the venv's python.exe is CPython's
#: launcher, which starts a SECOND interpreter process per run; Invoke-LockedPython runs that one
#: directly (_pyshim.ps1 header). Every shim moved the day it landed, so a `& $py` is a new one.
PY_LOOKUP_RE = re.compile(r"Get-Command\s+['\"]?(?:python|py)(?:\.exe)?\b", re.I)
#: a LOCAL interpreter run: `python <script/arg>` (not `python --version`, not a remote `python3`
#: inside an ssh string), or `& $py` with no resolver behind it.
PY_RUN_RE = re.compile(r"(?:^|[\s{;(|&])(?:python|py)(?:\.exe)?\s+(?=[($'\"]|[\w.\\/:-]+\.py\b)", re.I | re.M)
PY_AMP_RE = re.compile(r"&\s*\$py\b")
PY_RESOLVER_RE = re.compile(r"\b(?:Resolve|Get)-LockedPython\b")
PY_EXEMPT_RE = re.compile(r"#\s*pyshim-exempt:\s*\S")
#: a variable the resolver handed out, whatever its name ($py, $edgePy, $parkPy: reviewer 1057)
PY_RESOLVED_VAR_RE = re.compile(r"\$(\w+)\s*=\s*(?:Resolve|Get)-LockedPython\b")


def _launcher_call(code: str) -> str | None:
    """`& $<var>` on a variable the resolver set (or `$py`), else None."""
    names = {"py", *PY_RESOLVED_VAR_RE.findall(code)}
    m = re.search(r"&\s*\$(" + "|".join(sorted(map(re.escape, names))) + r")\b", code)
    return f"& ${m.group(1)}" if m else None


def audit_interpreter(name: str, text: str, target: str, target_text: str | None) -> list[str]:
    """R8: the registrar's preflight and the .ps1 it schedules run python through _pyshim.ps1."""
    problems: list[str] = []
    if PY_LOOKUP_RE.search(_code_only(text)):
        problems.append(f"{name}: R8 resolves python itself (Get-Command python/py) -- its preflight "
                        f"must prove the interpreter the TASK runs: . _pyshim.ps1; Get-LockedPython")
    if target_text is None or not target.lower().endswith(".ps1") or PY_EXEMPT_RE.search(target_text):
        return problems
    code = _code_only(target_text)
    if PY_LOOKUP_RE.search(code) or PY_RUN_RE.search(code) or (PY_AMP_RE.search(code) and not PY_RESOLVER_RE.search(code)):
        problems.append(f"{name}: R8 schedules '{target}', which runs python without _pyshim.ps1 -- "
                        f"use Resolve-LockedPython (scripts/.venv, the locked interpreter), or mark it "
                        f"`# pyshim-exempt: <why>`")
    elif m := _launcher_call(code):
        problems.append(f"{name}: R8 schedules '{target}', which runs `{m}` -- the venv's launcher, "
                        f"two interpreter processes per run; use `Invoke-LockedPython ${m[3:]} ...` (_pyshim.ps1)")
    return problems


STATUSFILE_RE = re.compile(r"-StatusFile\s+'([^']+)'")
#: the consumer's status reader (--reader); its NAME, for messages
READER = "the status reader"


def audit_status_readers(name: str, text: str, reader: str) -> list[str]:
    """R7: every status file this registrar declares is named in the brief's source."""
    return [f"{name}: R7 status file {f} has no reader -- _registrar.ps1 claims {READER} reads "
            f"it; add a formatter there (or drop -StatusFile)"
            for f in STATUSFILE_RE.findall(_code_only(text)) if f not in reader]


def selftest() -> int:
    def resolver(_):
        return None

    # The fixture carries R3, R4 and R6 because a CORRECT registrar now has all three. When they
    # were added this fixture still failed, which is the selftest doing its job: the rule
    # and the example of a healthy file have to move together or the rule is untestable.
    # The delay comparison and the state filter span lines exactly as the real files do, so a
    # rule that only reads one line cannot pass here and fail on the tree.
    good = (
        "# register-thing-task.ps1 -- arm the thing.\n"
        "$taskName = 'thing-daily'\n"
        "$runner = Join-Path $repoRoot 'scripts\\run-hidden.vbs'\n"
        "$sweep  = Join-Path $repoRoot 'scripts\\thing-audit.ps1'\n"
        "$expectedLogonDelay = 'PT5M'\n"
        "& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir\n"
        "$_logon = New-ScheduledTaskTrigger -AtLogOn -User $u\n"
        "$_wantDelay = [System.Xml.XmlConvert]::ToTimeSpan($expectedLogonDelay)\n"
        "$_catch = @($existing.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })\n"
        "if ($_catch.Count -ne 1 -or -not [string]$_catch[0].Delay -or\n"
        "    [System.Xml.XmlConvert]::ToTimeSpan([string]$_catch[0].Delay) -ne $_wantDelay) { $drift = $true }\n"
        "$_off = @($existing.Triggers | Where-Object {\n"
        "    $_.Enabled -ne $true -or [string]$_.EndBoundary -ne '' })\n"
        "if ($_off.Count -ne 0) { $drift = $true }\n"
        "  -Description 'Runs mcp/scripts/thing-audit.ps1 and writes status.'\n"
    )
    if audit_text("register-thing-task.ps1", good, resolver):
        print("SELFTEST FAILED: a correct registrar was flagged:",
              audit_text("register-thing-task.ps1", good, resolver))
        return 1

    # R1 fires on the exact defect found in the tree: right action, foreign tool in the prose.
    bad_desc = good.replace("Runs mcp/scripts/thing-audit.ps1 and writes status.",
                            "Runs webapp dom_scan.mjs against the live dashboard.")
    if not any("dom_scan.mjs" in p for p in audit_text("register-thing-task.ps1", bad_desc, resolver)):
        print("SELFTEST FAILED: R1 did not fire on a foreign tool in the Description")
        return 1

    # ...and MUST NOT fire when the registered script really does invoke that tool. This is the
    # false alarm that sank the first version of the rule; without this case the linter would be
    # re-shipped in its noisy form.
    def resolver_reaches(basename):
        return "node dom_scan.mjs --quiet" if basename == "thing-audit.ps1" else None

    if any("dom_scan.mjs" in p
           for p in audit_text("register-thing-task.ps1", bad_desc, resolver_reaches)):
        print("SELFTEST FAILED: R1 fired on a tool the registered script genuinely runs")
        return 1

    # ...and MUST STILL FIRE when the only other mention is in a COMMENT. This is the case that
    # defeated the rule on the real tree: a corrective note in the header naming the tool the
    # Description was wrong about was enough to vouch for it. Prose is not reachability.
    commented = bad_desc.replace(
        "# register-thing-task.ps1 -- arm the thing.",
        "# register-thing-task.ps1 -- arm the thing.\n# once wrongly said dom_scan.mjs here.")
    if not any("dom_scan.mjs" in p
               for p in audit_text("register-thing-task.ps1", commented, resolver)):
        print("SELFTEST FAILED: a comment mentioning the tool suppressed R1")
        return 1

    # A Description with no filenames at all is fine -- four healthy files depend on this.
    prose = good.replace("Runs mcp/scripts/thing-audit.ps1 and writes status.",
                         "Collects the fleet inventory each morning.")
    if audit_text("register-thing-task.ps1", prose, resolver):
        print("SELFTEST FAILED: plain-prose Description was flagged")
        return 1

    # R2 fires on the other half of the same paste.
    bad_head = good.replace("# register-thing-task.ps1 -- arm the thing.",
                            "# register-other-task.ps1 -- arm something else.")
    if not any("first header line" in p for p in audit_text("register-thing-task.ps1", bad_head, resolver)):
        print("SELFTEST FAILED: R2 did not fire on a mismatched first line")
        return 1

    # R3 fires when the worktree guard is absent -- the defect this family actually
    # committed, to a live task, while fixing dark detectors.
    no_guard = good.replace(
        "& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir\n", "")
    if not any("worktree guard" in x for x in audit_text("register-thing-task.ps1", no_guard, resolver)):
        print("SELFTEST FAILED: R3 did not fire on a registrar with no worktree guard")
        return 1

    # R3 must read CODE: a guard present only in a COMMENT is not a guard. This is the
    # state R3 shipped in, on all 11 files, with its own explanation vouching for it.
    commented_guard = good.replace(
        "& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir\n",
        "# we ask git rev-parse --path-format=absolute --git-common-dir here\n")
    if not any("worktree guard IN CODE" in x for x in audit_text("register-thing-task.ps1", commented_guard, resolver)):
        print("SELFTEST FAILED: a guard that exists only in a COMMENT satisfied R3")
        return 1

    # R3 must also reject the BARE comparison, which refuses every checkout.
    bare_guard = good.replace("--path-format=absolute --git-common-dir", "--git-common-dir")
    if not any("BARE rev-parse" in x for x in audit_text("register-thing-task.ps1", bare_guard, resolver)):
        print("SELFTEST FAILED: R3 accepted the bare rev-parse that refuses everywhere")
        return 1

    # R4 fires when a once-a-day task has no catch-up...
    no_catch = good.replace("$_logon = New-ScheduledTaskTrigger -AtLogOn -User $u\n", "")
    if not any("logon catch-up" in x for x in audit_text("register-thing-task.ps1", no_catch, resolver)):
        print("SELFTEST FAILED: R4 did not fire on a daily task with no catch-up")
        return 1

    # ...and when it HAS one that -Check cannot verify, which is the half review caught:
    # the trigger existed and the check compared the action only.
    unverifiable = good.replace("$expectedLogonDelay = 'PT5M'\n", "")
    if not any("-Check cannot verify" in x for x in audit_text("register-thing-task.ps1", unverifiable, resolver)):
        print("SELFTEST FAILED: R4 did not fire on a catch-up -Check cannot verify")
        return 1

    # ...and MUST NOT fire on a repeating task, which gets another slot within the hour.
    repeating = no_catch.replace("$taskName = 'thing-daily'\n",
                                 "$taskName = 'thing-hourly'\n"
                                 "$t = New-ScheduledTaskTrigger -Once -At $At -RepetitionInterval $h\n")
    if any("logon catch-up" in x for x in audit_text("register-thing-task.ps1", repeating, resolver)):
        print("SELFTEST FAILED: R4 fired on a repeating task, which self-heals")
        return 1

    # R4 READS CODE. A daily task that only MENTIONS the exemption token in a comment is not
    # repeating, and a comment naming -AtLogOn is not a catch-up. Both used to pass.
    for label, note in (("exempted by a comment", "# unlike the -RepetitionInterval siblings\n"),
                        ("catch-up supplied by a comment", "# add -AtLogOn here later\n")):
        if not any("logon catch-up" in x for x in audit_text("register-thing-task.ps1",
                                                          no_catch + note, resolver)):
            print(f"SELFTEST FAILED: R4 was {label} -- prose vouched for code")
            return 1

    # R5: a CORRECT repeating registrar is silent on every rule -- R4 exempt, R5 satisfied, and
    # R6 satisfied by the filter that also asks for an indefinite repetition.
    _off = ("$_off = @($existing.Triggers | Where-Object {\n"
            "    $_.Enabled -ne $true -or [string]$_.EndBoundary -ne '' })\n")
    _off_rep = _off.replace("-ne '' })", "-ne '' -or [string]$_.Repetition.Duration -ne '' })")
    rep_ok = repeating.replace(_off, _off_rep) + ("$expectedRepetition = 'PT1H'\n"
                          "$_want = [System.Xml.XmlConvert]::ToTimeSpan($expectedRepetition)\n"
                          "$_rep = @($existing.Triggers | Where-Object { [System.Xml.XmlConvert]::ToTimeSpan([string]$_.Repetition.Interval) -eq $_want })\n")
    if audit_text("register-thing-task.ps1", rep_ok, resolver):
        print("SELFTEST FAILED: a correct repeating registrar was flagged:",
              audit_text("register-thing-task.ps1", rep_ok, resolver))
        return 1
    # ...and fires when the interval is not held, or held only in a comment -- a line comment OR
    # a block comment, whose lines need not start with `#` and used to pass through as code.
    for label, bad in (("no $expectedRepetition", rep_ok.replace("$expectedRepetition = 'PT1H'\n", "")),
                       ("$expectedRepetition only in a comment",
                        rep_ok.replace("$expectedRepetition = 'PT1H'\n", "# $expectedRepetition = 'PT1H'\n")),
                       ("$expectedRepetition only inside a <# block comment #>",
                        rep_ok.replace("$expectedRepetition = 'PT1H'\n",
                                       "<#\n$expectedRepetition = 'PT1H'\n#>\n")),
                       ("an interval -Check never reads",
                        rep_ok.replace("$_rep = @($existing.Triggers | Where-Object { [System.Xml.XmlConvert]::ToTimeSpan([string]$_.Repetition.Interval) -eq $_want })\n", ""))):
        if not any("cannot verify the interval" in x
                   for x in audit_text("register-thing-task.ps1", bad, resolver)):
            print(f"SELFTEST FAILED: R5 did not fire on a repeating task with {label}")
            return 1

    # R4's VERIFICATION HALF, which had never been seen to fail: no case removed the -Check code
    # that finds the logon trigger. Removed outright, hidden in a block comment, or explained
    # away by a trailing comment, each must still report the catch-up as unverifiable -- and so
    # must the delay, and R5's interval comparison.
    _catch = ("$_catch = @($existing.Triggers | Where-Object { $_.CimClass.CimClassName -eq "
              "'MSFT_TaskLogonTrigger' })\n")
    _rep = "$_rep = @($existing.Triggers | Where-Object { [System.Xml.XmlConvert]::ToTimeSpan([string]$_.Repetition.Interval) -eq $_want })\n"
    for label, bad, want in (
        ("no -Check comparison for the logon trigger", good.replace(_catch, ""),
         "-Check cannot verify"),
        ("the -Check comparison inside a block comment", good.replace(_catch, "<#\n" + _catch + "#>\n"),
         "-Check cannot verify"),
        ("$expectedLogonDelay inside a block comment",
         good.replace("$expectedLogonDelay = 'PT5M'\n", "<#\n$expectedLogonDelay = 'PT5M'\n#>\n"),
         "-Check cannot verify"),
        ("the -Check comparison only in a trailing comment",
         good.replace(_catch, "$x = 1  # -Check matches CimClassName -eq 'MSFT_TaskLogonTrigger'\n"),
         "-Check cannot verify"),
        ("-AtLogOn supplied only by a trailing comment",
         good.replace("$_logon = New-ScheduledTaskTrigger -AtLogOn -User $u\n",
                      "$y = 1  # for the -AtLogOn trigger\n"),
         "logon catch-up"),
        ("the interval comparison inside a block comment",
         rep_ok.replace(_rep, "<#\n" + _rep + "#>\n"), "cannot verify the interval"),
        ("an interval compared only in a trailing comment",
         rep_ok.replace(_rep, "$x = 1  # compared against Repetition.Interval\n"),
         "cannot verify the interval"),
    ):
        if not any(want in x for x in audit_text("register-thing-task.ps1", bad, resolver)):
            print(f"SELFTEST FAILED: {label} was accepted as verification")
            return 1

    # A `#` INSIDE QUOTES is not a comment. The quoted `#` sits BEFORE the comparison that matters:
    # the first version of this case put it after, so a strip that ignored quotes cut the line
    # at a point that changed nothing and the case passed with quote tracking deleted.
    quoted = good.replace(_catch, _catch.replace(
        "{ $_.CimClass", "{ $_.Description -ne 'a # b' -and $_.CimClass"))
    if audit_text("register-thing-task.ps1", quoted, resolver):
        print("SELFTEST FAILED: a # inside a quoted string was treated as a comment:",
              audit_text("register-thing-task.ps1", quoted, resolver))
        return 1

    # EVERY REAL WAY TO CREATE A LOGON TRIGGER counts, case-insensitively -- and the bare class
    # name does NOT, because that is the -Check token and would let verification vouch for a
    # trigger nothing creates. PowerShell variables are case-insensitive too.
    _logon = "$_logon = New-ScheduledTaskTrigger -AtLogOn -User $u\n"
    for label, form in (("-AtLogon (lower-case o)", "$_logon = New-ScheduledTaskTrigger -AtLogon -User $u\n"),
                        ("schtasks /SC ONLOGON", "& schtasks /Create /TN x /SC onlogon /TR y\n"),
                        ("a task-XML <LogonTrigger>", "$xml = '<LogonTrigger><Delay>PT5M</Delay></LogonTrigger>'\n"),
                        ("a CIM-built trigger",
                         "$t = New-CimInstance -CimClass (Get-CimClass MSFT_TaskLogonTrigger) -ClientOnly\n")):
        if audit_text("register-thing-task.ps1", good.replace(_logon, form), resolver):
            print(f"SELFTEST FAILED: a logon trigger created by {label} was not recognised")
            return 1
    if not any("logon catch-up" in x for x in audit_text(
            "register-thing-task.ps1",
            good.replace(_logon, "$cls = 'MSFT_TaskLogonTrigger'\n"), resolver)):
        print("SELFTEST FAILED: the bare trigger class name was accepted as CREATING a trigger")
        return 1
    if audit_text("register-thing-task.ps1",
                  good.replace("$expectedLogonDelay = 'PT5M'", "$ExpectedLogonDelay = 'PT5M'"), resolver):
        print("SELFTEST FAILED: $ExpectedLogonDelay (the same PowerShell variable) was rejected")
        return 1

    # ROUND 4. Each case below is one the reviewer measured passing CLEAN.
    #
    # (a) A -Check that finds the trigger but never COMPARES its delay, and one that mentions the
    # interval but compares nothing -- the drift report's own message line mentions it.
    _delay = ("if ($_catch.Count -ne 1 -or -not [string]$_catch[0].Delay -or\n"
              "    [System.Xml.XmlConvert]::ToTimeSpan([string]$_catch[0].Delay) -ne $_wantDelay) { $drift = $true }\n")
    if good.count(_delay) != 1:
        print("SELFTEST FAILED: the delay-comparison probe no longer matches the fixture")
        return 1
    if not any("-Check cannot verify" in x
               for x in audit_text("register-thing-task.ps1", good.replace(_delay, ""), resolver)):
        print("SELFTEST FAILED: a -Check that never compares the logon DELAY was accepted")
        return 1
    no_cmp = rep_ok.replace(_rep, "$_rep = @($existing.Triggers)\n"
                            "$_have = $existing.Triggers | ForEach-Object { $_.Repetition.Interval }\n")
    if not any("cannot verify the interval" in x
               for x in audit_text("register-thing-task.ps1", no_cmp, resolver)):
        print("SELFTEST FAILED: a -Check that MENTIONS the interval but compares nothing passed R5")
        return 1

    guarded = no_cmp + "if ($null -eq $_want) { throw 'no interval' }\n"
    if not any("cannot verify the interval" in x
               for x in audit_text("register-thing-task.ps1", guarded, resolver)):
        print("SELFTEST FAILED: a `$null -eq $_want` guard was accepted as the interval comparison")
        return 1
    in_string = rep_ok.replace("$_want = [System.Xml.XmlConvert]::ToTimeSpan($expectedRepetition)\n",
                               "Write-Output '$_want = [System.Xml.XmlConvert]::ToTimeSpan($expectedRepetition)'\n")
    if not any("cannot verify the interval" in x
               for x in audit_text("register-thing-task.ps1", in_string, resolver)):
        print("SELFTEST FAILED: the wanted interval 'assigned' inside a string passed R5")
        return 1

    # (b) GLUED comments. PowerShell starts a comment at a `#` with no space before it after a
    # string, a number, a variable or a closing paren -- measured against its own parser. Each
    # of these carried the one token its rule needed, and each linted clean.
    _guard = "& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir\n"
    for label, bad, want in (
        ("the -Check glued after a string", good.replace(_catch, "$x = 'a'# CimClassName -eq 'MSFT_TaskLogonTrigger'\n"), "-Check cannot verify"),
        ("the -Check glued after a number", good.replace(_catch, "$x = 1# CimClassName -eq 'MSFT_TaskLogonTrigger'\n"), "-Check cannot verify"),
        ("the trigger glued after a variable",
         good.replace(_logon, "$y = $u# New-ScheduledTaskTrigger -AtLogOn -User $u\n"), "logon catch-up"),
        ("the guard glued after a paren", good.replace(_guard, "$z = @()# --path-format=absolute --git-common-dir\n"), "worktree guard"),
        ("the interval glued after a string", rep_ok.replace(_rep, "$x = 'x'# -eq $_want Repetition.Interval\n"), "cannot verify the interval"),
        # a backtick-escaped quote OUTSIDE a string opened a false quote and kept a real comment
        ("a comment after an escaped quote", good.replace(_catch, "Write-Output `' # CimClassName -eq 'MSFT_TaskLogonTrigger'\n"), "-Check cannot verify"),
    ):
        if not any(want in x for x in audit_text("register-thing-task.ps1", bad, resolver)):
            print(f"SELFTEST FAILED: {label} was read as code")
            return 1
    # ...and the one place `#` is NOT a comment, a bareword, must stay code: `task#1` sits before
    # the only token that creates the trigger, so a strip that cut every `#` would lose it.
    bareword = good.replace(_logon, "& schtasks /Create /TN task#1 /SC ONLOGON /TR x\n")
    if audit_text("register-thing-task.ps1", bareword, resolver):
        print("SELFTEST FAILED: a # inside a bareword was treated as a comment:",
              audit_text("register-thing-task.ps1", bareword, resolver))
        return 1

    # (c) PROSE THAT IS NOT A COMMENT. The Description is a string an operator reads, and a
    # Get-CimClass LOOKUP creates nothing; each satisfied R4's creation half.
    desc_only = good.replace(_logon, "$noop = 1\n").replace(
        "and writes status.",
        "and writes status; a New-ScheduledTaskTrigger -AtLogOn catch-up covers a missed slot.")
    if not any("logon catch-up" in x for x in audit_text("register-thing-task.ps1", desc_only, resolver)):
        print("SELFTEST FAILED: -AtLogOn named only in the Description was accepted as a trigger")
        return 1
    lookup = good.replace(_logon, "$cls = Get-CimClass -Namespace Root/Microsoft/Windows/TaskScheduler "
                                  "-ClassName MSFT_TaskLogonTrigger\n")
    if not any("logon catch-up" in x for x in audit_text("register-thing-task.ps1", lookup, resolver)):
        print("SELFTEST FAILED: a Get-CimClass lookup was accepted as CREATING a trigger")
        return 1

    # WHEN A RULE IS NARROWED, THE PROBES BESIDE IT CAN STOP PROBING. Anchoring creation to its
    # command made three earlier cases fire whether or not the defence they test existed, because
    # their prose never held the full command -- reading raw text, treating `$u#` as a bareword and
    # counting the Description all survived a green suite. Each probe now carries the whole
    # command, so the only thing between it and a pass is the defence under test.
    commented = good.replace(_logon, "# " + _logon)
    if not any("logon catch-up" in x for x in audit_text("register-thing-task.ps1", commented, resolver)):
        print("SELFTEST FAILED: a commented-out creating line was accepted as a trigger")
        return 1
    message = good.replace(_logon, 'Write-Output "  expected: 1 daily + 1 -AtLogOn trigger"\n')
    if not any("logon catch-up" in x for x in audit_text("register-thing-task.ps1", message, resolver)):
        print("SELFTEST FAILED: -AtLogOn named only in a message string was accepted as a trigger")
        return 1

    # ROUND 6 (2026-09-21): THE DELAY AS A DURATION, AND WHETHER A TRIGGER CAN FIRE AT ALL.
    #
    # Every probe here goes through _sub, which REFUSES a replacement that matches nothing. A
    # probe whose target text has drifted away from the fixture tests the fixture unchanged and
    # passes or fails for a reason that is not the rule -- the "probes stop probing" failure
    # above, made loud instead of silent.
    def _sub(text: str, old: str, new: str) -> str:
        if text.count(old) != 1:
            raise AssertionError(f"selftest probe target is not in the fixture exactly once: {old!r}")
        return text.replace(old, new)

    # R4 compares a DURATION. The first case is the rule this one replaced: it REQUIRED the string
    # form, so it enforced the comparison that can call a correct task drifted forever.
    _want_line = "$_wantDelay = [System.Xml.XmlConvert]::ToTimeSpan($expectedLogonDelay)\n"
    _cmp = "[System.Xml.XmlConvert]::ToTimeSpan([string]$_catch[0].Delay) -ne $_wantDelay"
    for label, bad in (
        ("the delay compared as a STRING",
         _sub(_sub(good, _want_line, ""), _cmp, "$_catch[0].Delay -ne $expectedLogonDelay")),
        ("the wanted delay converted and compared with ITSELF",
         _sub(good, _cmp, "[System.Xml.XmlConvert]::ToTimeSpan($expectedLogonDelay) -ne $_wantDelay")),
        ("the live delay compared with some OTHER variable",
         _sub(good, _cmp, "[System.Xml.XmlConvert]::ToTimeSpan([string]$_catch[0].Delay) -ne $_wantDelayOld")),
        ("only a null guard on the wanted delay", _sub(good, _cmp, "$null -eq $_wantDelay")),
        ("the wanted delay 'assigned' inside a string",
         _sub(good, _want_line, "Write-Output '" + _want_line.rstrip("\n") + "'\n")),
        ("the wanted delay assigned only in a comment", _sub(good, _want_line, "# " + _want_line)),
    ):
        if not any("-Check cannot verify" in x for x in audit_text("register-thing-task.ps1", bad, resolver)):
            print(f"SELFTEST FAILED: R4 accepted {label}")
            return 1
    for label, ok in (
        ("the delay compared with -eq",
         _sub(good, _cmp, "-not ([System.Xml.XmlConvert]::ToTimeSpan([string]$_catch[0].Delay) -eq $_wantDelay)")),
        # PowerShell variables, type names and members are all case-insensitive.
        ("a comparison spelled in another case",
         _sub(_sub(good, _want_line, "$_WantDelay = [system.xml.xmlconvert]::totimespan($ExpectedLogonDelay)\n"),
              _cmp, "[system.xml.xmlconvert]::totimespan([string]$_catch[0].delay) -NE $_wantdelay")),
    ):
        if audit_text("register-thing-task.ps1", ok, resolver):
            print(f"SELFTEST FAILED: R4 rejected {label}:", audit_text("register-thing-task.ps1", ok, resolver))
            return 1

    # R5, same test: the constant compared with itself is true on every task whatever the trigger
    # holds, and a local cannot be told apart from one that holds the constant.
    _rep_cmp = "[System.Xml.XmlConvert]::ToTimeSpan([string]$_.Repetition.Interval) -eq $_want"
    for label, bad in (
        ("the wanted interval converted and compared with ITSELF",
         _sub(rep_ok, _rep_cmp, "[System.Xml.XmlConvert]::ToTimeSpan($expectedRepetition) -eq $_want")),
        ("the live interval read through a local",
         _sub(rep_ok, _rep_cmp, "($_iv = [string]$_.Repetition.Interval) -and "
                                "[System.Xml.XmlConvert]::ToTimeSpan($_iv) -eq $_want")),
    ):
        if not any("cannot verify the interval" in x
                   for x in audit_text("register-thing-task.ps1", bad, resolver)):
            print(f"SELFTEST FAILED: R5 accepted {label}")
            return 1

    # R6 -- the state filter. Each case removes or weakens ONE part of it, and each must fire.
    _state = "    $_.Enabled -ne $true -or [string]$_.EndBoundary -ne '' })\n"
    _count = "if ($_off.Count -ne 0) { $drift = $true }\n"
    _early = ("$_off = @($existing.Triggers | Where-Object { $_.Enabled -ne $true })\n"
              "if ([string]$_catch[0].EndBoundary -ne '') { $drift = $true }\n" + _count)
    for label, bad in (
        ("no state filter at all", _sub(_sub(good, _off, ""), _count, "")),
        ("a filter that never reads Enabled", _sub(good, _state, "    [string]$_.EndBoundary -ne '' })\n")),
        ("a filter that never reads EndBoundary", _sub(good, _state, "    $_.Enabled -ne $true })\n")),
        # -eq $false reads an Enabled that did not come back at all as a trigger that is on.
        ("Enabled tested with -eq $false", _sub(good, "$_.Enabled -ne $true", "$_.Enabled -eq $false")),
        ("a filter whose count nothing tests", _sub(good, _count, "")),
        ("its count tested against 1, not 0", _sub(good, _count, "if ($_off.Count -ne 1) { $drift = $true }\n")),
        ("the count of a DIFFERENT filter tested", _sub(good, _count, "if ($_catch.Count -ne 0) { $drift = $true }\n")),
        ("a filter over ONE trigger, not all of them",
         _sub(good, "$_off = @($existing.Triggers |", "$_off = @($_catch |")),
        ("the filter inside a block comment", _sub(good, _off, "<#\n" + _off + "#>\n")),
        ("the filter commented out", _sub(good, _off, "".join("# " + ln + "\n" for ln in _off.splitlines()))),
        ("the filter 'assigned' inside a string",
         _sub(good, _off, "Write-Output '" + " ".join(_off.split()) + "'\n")),
        # EndBoundary read on ONE trigger, outside the filter, with a later `})` in the file: the
        # filter body must end at its own `})`, not the last one.
        ("EndBoundary compared outside the filter, on one trigger",
         _sub(_sub(_sub(good, _off, ""), _count, ""), "$expectedLogonDelay = 'PT5M'\n",
              "$expectedLogonDelay = 'PT5M'\n" + _early)),
        ("a repeating filter that never reads Repetition.Duration", _sub(rep_ok, _off_rep, _off)),
        # REVIEWER ROUND 1. Each of these kept every token the rule used to read.
        # Uncast, $null -ne '' is True: the guard fires on every healthy trigger (measured live).
        ("EndBoundary compared UNCAST", _sub(good, "[string]$_.EndBoundary", "$_.EndBoundary")),
        ("Repetition.Duration compared UNCAST",
         _sub(rep_ok, "[string]$_.Repetition.Duration", "$_.Repetition.Duration")),
        # One trigger's fields, asked N times, instead of the one the filter is visiting.
        ("Enabled read from ONE trigger inside the filter",
         _sub(good, "$_.Enabled -ne $true", "$_catch[0].Enabled -ne $true")),
        ("EndBoundary read from ONE trigger inside the filter",
         _sub(good, "[string]$_.EndBoundary", "[string]$_catch[0].EndBoundary")),
        # ...and Duration, whose `$_` requirement shipped with no probe (reviewer, round 2).
        ("Repetition.Duration read from ONE trigger inside the filter",
         _sub(rep_ok, "[string]$_.Repetition.Duration", "[string]$existing.Triggers[0].Repetition.Duration")),
        # -and passes a trigger that is disabled but has no end date: silent, not loud.
        ("the tests joined by -and", _sub(good, "$_.Enabled -ne $true -or", "$_.Enabled -ne $true -and")),
    ):
        if not any("can FIRE" in x for x in audit_text("register-thing-task.ps1", bad, resolver)):
            print(f"SELFTEST FAILED: R6 accepted {label}")
            return 1
    for label, ok in (
        ("the count tested with -gt 0", _sub(good, "$_off.Count -ne 0", "$_off.Count -gt 0")),
        ('EndBoundary and Duration compared with ""',
         _sub(rep_ok, "-ne '' -or [string]$_.Repetition.Duration -ne ''",
              '-ne "" -or [string]$_.Repetition.Duration -ne ""')),
        ("a filter spelled in another case",
         _sub(_sub(rep_ok, "$_off = @($existing.Triggers | Where-Object {", "$_OFF = @($Existing.triggers | where-object {"),
              _off_rep.splitlines()[1] + "\n",
              "    $_.enabled -NE $TRUE -or [string]$_.endboundary -NE '' -or [string]$_.repetition.duration -NE '' })\n")),
    ):
        if audit_text("register-thing-task.ps1", ok, resolver):
            print(f"SELFTEST FAILED: R6 rejected {label}:", audit_text("register-thing-task.ps1", ok, resolver))
            return 1

    # (d) THE SCOPE TEST MUST NOT LOSE A REGISTRATION TO A MIS-TOKENISED `#`. Quote state resets
    # per line, so `"$("task #1")"` looks like a comment start to the tokenizer and the parser
    # disagrees. For R1-R6 an over-cut is loud; for scope it hid the file entirely.
    hidden = ("# register-thing-task.ps1 -- arm the thing.\n"
              'Write-Output "arming $("task #1")"; Register-ScheduledTask -TaskName x\n')
    if not any("sets no $taskName" in x for x in audit_text("register-thing-task.ps1", hidden, resolver)):
        print("SELFTEST FAILED: a registration after a mis-tokenised # dropped the file out of scope")
        return 1

    # Non-task registrars are out of scope and must stay silent.
    if audit_text("register-agents.ps1", "# register-agents.ps1 -- charters.\n", resolver):
        print("SELFTEST FAILED: a non-task registrar was flagged")
        return 1

    # -- THE SCOPE HOLE, pinned from both sides. --
    # A DOUBLE-quoted $taskName is in scope. This exact file, single-quoted, fails R3; before
    # 2026-09-20 the double-quoted spelling of it returned NOTHING, which is how
    # docker-maint/register-task.ps1 read as clean.
    dq_no_guard = no_guard.replace("$taskName = 'thing-daily'", '$taskName = "thing-daily"')
    if not any("worktree guard" in x for x in audit_text("register-thing-task.ps1", dq_no_guard, resolver)):
        print("SELFTEST FAILED: a double-quoted $taskName put a registrar out of scope")
        return 1
    # ...and the quote style alone is not a defect: the correct file, double-quoted, is clean.
    dq_good = good.replace("$taskName = 'thing-daily'", '$taskName = "thing-daily"')
    if audit_text("register-thing-task.ps1", dq_good, resolver):
        print("SELFTEST FAILED: a correct registrar was flagged for its quote style:",
              audit_text("register-thing-task.ps1", dq_good, resolver))
        return 1

    # A file that REGISTERS a task with no readable $taskName fails closed, in both forms --
    # the second is the shape the docker-maint registrar used.
    for label, body in (
            ("Register-ScheduledTask", "Register-ScheduledTask -TaskName $n -Action $a\n"),
            ("schtasks /Create", '& schtasks /Create /TN "$name" /TR "wscript.exe x" /SC MONTHLY\n')):
        unread = "# register-x-task.ps1 -- arm x.\n$name = 'x'\n" + body
        if not any("sets no $taskName" in x for x in audit_text("register-x-task.ps1", unread, resolver)):
            print(f"SELFTEST FAILED: a file calling {label} with no $taskName was out of scope")
            return 1
    # ...but PROSE about registering is not registering: the charter/hook installers must stay
    # silent even when a comment names the cmdlet.
    prose_only = "# register-hooks.ps1 -- hooks, unlike Register-ScheduledTask, arm instantly.\n"
    if audit_text("register-hooks.ps1", prose_only, resolver):
        print("SELFTEST FAILED: a COMMENT naming Register-ScheduledTask pulled a file into scope")
        return 1

    # DISCOVERY recurses, and selects on the file NAME, not the path.
    listed = ["register-doc-rot-task.ps1", "docker-maint/register-task.ps1",
              "docker-maint/compact-docker-disk.ps1", "unregister-x.ps1", "register-notes.md", ""]
    if select_registrars(listed) != ["docker-maint/register-task.ps1", "register-doc-rot-task.ps1"]:
        print("SELFTEST FAILED: discovery did not select exactly the registrars at any depth:",
              select_registrars(listed))
        return 1
    # A target written Windows-style resolves under scripts/ on a POSIX runner too; before,
    # 'docker-maint\x.ps1' was one filename with a backslash in it and R1 lost the script.
    root = pathlib.PurePosixPath("/r/scripts")
    if target_path(root, "docker-maint\\x.ps1") != pathlib.PurePosixPath("/r/scripts/docker-maint/x.ps1"):
        print("SELFTEST FAILED: a backslashed target did not resolve to a nested path")
        return 1

    # -- DELEGATION. A registrar that loads AND calls _registrar.ps1 answers R1, R2 and the
    # schedule choice; R3-R6 move to the helper. Both directions, and both halves of "delegates".
    load = ("try { . (Join-Path $McpKitScripts '_registrar.ps1'); $null = Get-Command "
            "Invoke-TaskRegistrar -CommandType Function -ErrorAction Stop } catch { exit 2 }\n")
    delegating = ("# register-thing-task.ps1 -- arm the thing.\n" + load +
                  "$taskName = 'thing-daily'\n"
                  "$sweep = Join-Path $repoRoot 'scripts\\thing-audit.ps1'\n"
                  "Invoke-TaskRegistrar -TaskName $taskName -Payload $sweep -At $At "
                  "-Check:$Check -Remove:$Remove `\n"
                  "    -LogonDelay 'PT5M' -TimeLimitMinutes 5 `\n"
                  "    -Description 'Runs mcp/scripts/thing-audit.ps1 and writes status.'\n")
    if audit_text("register-thing-task.ps1", delegating, resolver):
        print("SELFTEST FAILED: a correct delegating registrar was flagged:",
              audit_text("register-thing-task.ps1", delegating, resolver))
        return 1
    if audit_text("register-thing-task.ps1", delegating.replace("-LogonDelay 'PT5M'", "-Repetition 'PT1H'"),
                  resolver):
        print("SELFTEST FAILED: a correct repeating delegating registrar was flagged")
        return 1
    if audit_text("register-thing-task.ps1",
                  delegating.replace("-LogonDelay 'PT5M'", "-LogonDelay 'PT5M' -Repetition 'PT1H'"), resolver):
        print("SELFTEST FAILED: a repeating registrar with a logon run (both schedules) was flagged")
        return 1
    for label, bad, want in (
            ("neither schedule", delegating.replace("-LogonDelay 'PT5M' ", ""), "neither"),
            # The schedule has to be an ARGUMENT to the call, not a line after it ends.
            ("the schedule after the call ends",
             delegating.replace("-LogonDelay 'PT5M' -TimeLimitMinutes 5 `\n", "-TimeLimitMinutes 5\n")
             + "$x = '-LogonDelay'\n", "neither"),
            # Delegation read from CODE: a load only in a comment, or a call with no load, is not
            # delegation, and the inline rules must still fire.
            ("the load only in a comment", delegating.replace(load, "# " + load), "worktree guard"),
            ("a call with no load", delegating.replace(load, ""), "worktree guard"),
            # The -Check the helper proves is only reached through a FORWARDED switch.
            ("-Check not forwarded", delegating.replace(" -Check:$Check", ""), "-Check:$Check"),
            ("-Remove not forwarded", delegating.replace(" -Remove:$Remove", ""), "-Remove:$Remove"),
            ("-Check wired to the wrong switch",
             delegating.replace("-Check:$Check", "-Check:$Remove"), "-Check:$Check"),
            ("R1 on a delegating registrar", delegating.replace(
                "Runs mcp/scripts/thing-audit.ps1", "Runs webapp dom_scan.mjs"), "dom_scan.mjs"),
    ):
        if not any(want in x for x in audit_text("register-thing-task.ps1", bad, resolver)):
            print(f"SELFTEST FAILED: delegation accepted {label}:",
                  audit_text("register-thing-task.ps1", bad, resolver))
            return 1

    # THE HELPER ITSELF: the real file must be clean, and every way of breaking one half must
    # fire. Read from disk like native-call-lint reads _native.ps1 -- a fixture copy would drift.
    try:
        real = _helper_path().read_text(encoding="utf-8")
    except OSError as e:
        print(f"SELFTEST FAILED: cannot read {HELPER} ({e})")
        return 1
    if audit_helper(real):
        print(f"SELFTEST FAILED: the real {HELPER} was flagged:", audit_helper(real))
        return 1
    _catch_off = "        $_.Enabled -ne $true -or [string]$_.EndBoundary -ne '' })\n"
    for label, old, new, want in (
            ("a bare rev-parse", "--path-format=absolute ", "", "BARE"),
            ("no -AtLogOn trigger", "New-ScheduledTaskTrigger -AtLogOn", "New-ScheduledTaskTrigger -Daily",
             "logon catch-up"),
            ("the catch-up -Check never called",
             "            Assert-TaskCatchUp $existing", "            # Assert-TaskCatchUp $existing",
             "never calls Assert-TaskCatchUp"),
            ("the repetition -Check never called",
             "            Assert-TaskRepetition $existing", "            $null = $existing",
             "never calls Assert-TaskRepetition"),
            ("no daily state filter", _catch_off, "        $false })\n", "can FIRE"),
            ("no Duration term in the repeating filter",
             " -or [string]$_.Repetition.Duration -ne '' })", " })", "can FIRE"),
            ("the interval never compared",
             "([System.Xml.XmlConvert]::ToTimeSpan([string]$_.Repetition.Interval) -eq $_want)", "$true",
             "cannot verify the interval"),
            ("the delay compared as a STRING",
             "[System.Xml.XmlConvert]::ToTimeSpan([string]$_catch[0].Delay) -ne $_wantDelay",
             "[string]$_catch[0].Delay -ne $expectedLogonDelay", "-Check cannot verify"),
            ("no repeating trigger created", "-RepetitionInterval ([System", "-Once ([System",
             "never creates a -RepetitionInterval"),
            ("the repeating task's logon run never checked",
             "                Assert-TaskCatchUp $existing $taskName $LogonDelay 'repeating'\n", "",
             "kind 'repeating'"),
            ("a -Check function renamed away", "function Assert-TaskRepetition {",
             "function Assert-EdgeRepeat {", "defines no function Assert-TaskRepetition"),
    ):
        if old not in real:
            print(f"SELFTEST FAILED: helper mutant '{label}' no longer applies -- {old!r} is gone")
            return 1
        if not any(want in x for x in audit_helper(real.replace(old, new))):
            print(f"SELFTEST FAILED: the helper with {label} was accepted:",
                  audit_helper(real.replace(old, new)))
            return 1

    # R7, both directions, and never out of a comment.
    r7 = "Invoke-TaskRegistrar -TaskName $t `\n    -StatusFile 'thing-status.json' `\n"
    if not audit_status_readers("register-thing-task.ps1", r7, "MEMINDEX = 'other.json'"):
        print("SELFTEST FAILED: R7 accepted a status file no reader names")
        return 1
    if audit_status_readers("register-thing-task.ps1", r7, "X = '.claude/thing-status.json'"):
        print("SELFTEST FAILED: R7 fired on a status file the reader names")
        return 1
    if audit_status_readers("register-thing-task.ps1", "# -StatusFile 'thing-status.json'\n", ""):
        print("SELFTEST FAILED: R7 read a status file out of a COMMENT")
        return 1

    shim_ok = ("$script = Join-Path $PSScriptRoot 'x.py'\n. (Join-Path $PSScriptRoot '_pyshim.ps1')\n"
               "$py = Resolve-LockedPython -Script $script -Unchecked 'x'\nInvoke-LockedPython $py $script\n")
    shim_own = ("$script = Join-Path $PSScriptRoot 'x.py'\n"
                "$py = (Get-Command python.exe -ErrorAction SilentlyContinue).Source\n& $py $script\n")
    shim_bare = "& python (Join-Path $PSScriptRoot 'x.py')\n"
    if audit_interpreter("r.ps1", "", "x-run.ps1", shim_ok):
        print("SELFTEST FAILED: R8 fired on a shim that runs python through Resolve-LockedPython")
        return 1
    for label, body in (("its own Get-Command python.exe", shim_own), ("a bare `python`", shim_bare)):
        if not audit_interpreter("r.ps1", "", "x-run.ps1", body):
            print(f"SELFTEST FAILED: R8 accepted a shim that resolves python with {label}")
            return 1
    if not audit_interpreter("r.ps1", "", "x-run.ps1", shim_ok.replace("Invoke-LockedPython $py", "& $py")):
        print("SELFTEST FAILED: R8 accepted a shim that runs the venv launcher with `& $py` (two processes)")
        return 1
    other = ". (Join-Path $PSScriptRoot '_pyshim.ps1')\n$edgePy = Get-LockedPython\n$o = & $edgePy $gate 2>&1\n"
    if not audit_interpreter("r.ps1", "", "x.ps1", other):
        print("SELFTEST FAILED: R8 missed `& $edgePy` -- a launcher call on a resolver variable not named $py")
        return 1
    if audit_interpreter("r.ps1", "", "x.ps1", other.replace("& $edgePy", "Invoke-LockedPython $edgePy")
                         + "& $other $x\n"):
        print("SELFTEST FAILED: R8 fired on `& $other`, a variable the resolver never set")
        return 1
    if audit_interpreter("r.ps1", "", "x-run.ps1", "# pyshim-exempt: builds the venv\n" + shim_bare):
        print("SELFTEST FAILED: R8 ignored a pyshim-exempt waiver")
        return 1
    for ref in ("$c = Join-Path $PSScriptRoot 'x.py'\n", "python --version\n",
                "ssh box 'python3 /root/x.py'\n", "Check 'ssh under python under bash' $x\n", "$t = @{ 'ops_app.py' = $true }\n"):
        if audit_interpreter("r.ps1", "", "x-run.ps1", ref):
            print(f"SELFTEST FAILED: R8 read a reference as a local python run: {ref!r}")
            return 1
    if audit_interpreter("r.ps1", "", "x-run.ps1", "# & python x.py' -- the old way\n"):
        print("SELFTEST FAILED: R8 read a python run out of a COMMENT")
        return 1
    if not audit_interpreter("r.ps1", "$selfTest = { $py = (Get-Command python.exe).Source }\n", "x.py", None):
        print("SELFTEST FAILED: R8 accepted a registrar preflight that resolves python itself")
        return 1
    if audit_interpreter("r.ps1", "$selfTest = { . (Join-Path $PSScriptRoot '_pyshim.ps1'); $py = Get-LockedPython }\n",
                         "x.py", None):
        print("SELFTEST FAILED: R8 fired on a preflight that uses Get-LockedPython")
        return 1

    # VALUES ROWS (audit_row / audit_values), both directions.
    row = {"task_name": "x-daily", "python_script": "{root}\\scripts\\x.py", "at": "06:00",
           "logon_delay": "PT5M", "status_file": "x-status.json",
           "description": "Runs mcp/scripts/x.py and writes x-status.json."}
    def rres(t):
        return "import helper_y\nsubprocess.run(['node', 'dom_scan.mjs'])\n" if t.endswith("x.py") else None
    if audit_row(row, rres, "X = 'x-status.json'"):
        print("SELFTEST FAILED: a good row was flagged:", audit_row(row, rres, "X = 'x-status.json'"))
        return 1
    checks = (
        ({**row, "description": "Runs dom_scan.mjs and stale.ps1."}, "stale.ps1", "R1 missed a file neither the row nor its script reaches"),
        ({k: v for k, v in row.items() if k != "logon_delay"}, "neither logon_delay nor repetition", "a row with no schedule choice passed"),
        ({**row, "description": ""}, "no description", "a blank description passed"),
        ({k: v for k, v in row.items() if k != "python_script"}, "cannot tell what it runs", "a row with no target passed"),
    )
    for bad, want, msg in checks:
        if not any(want in x for x in audit_row(bad, rres, "X = 'x-status.json'")):
            print(f"SELFTEST FAILED: {msg}:", audit_row(bad, rres, "X = 'x-status.json'"))
            return 1
    if audit_row({**row, "description": "Runs dom_scan.mjs."}, rres, "X = 'x-status.json'"):
        print("SELFTEST FAILED: R1 fired on a file the row's script reaches")
        return 1
    if not any("R7" in x for x in audit_row(row, rres, "X = 'other.json'")):
        print("SELFTEST FAILED: R7 accepted a row status file no reader names")
        return 1
    if audit_row({**row, "repetition": "PT1H", "logon_delay": None}, rres, "x-status.json"):
        print("SELFTEST FAILED: a repeating row was flagged for its schedule")
        return 1
    doc = '{"root": "..", "tasks": [%s, %s]}'
    one = json.dumps(row)
    vp, vb, n = audit_values("tasks.json", doc % (one, one), lambda _r: rres, "x-status.json")
    if n != 2 or vb or not any("declared twice" in x for x in vp):
        print("SELFTEST FAILED: a task declared twice in tasks.json passed:", vp, vb, n)
        return 1
    for broken in ("{", '{"tasks": []}', "[1]"):
        vp, vb, n = audit_values("tasks.json", broken, lambda _r: rres, None)
        if not vb or n:
            print(f"SELFTEST FAILED: an unreadable/empty tasks.json was not BLIND: {broken!r}")
            return 1
    if select_values(["tasks.json", "sub/tasks.json", "tasks.json.bak", "x.json"]) != ["sub/tasks.json", "tasks.json"]:
        print("SELFTEST FAILED: values discovery did not select tasks.json at any depth")
        return 1
    if resolve_row_target("C:\\abs\\x.py", pathlib.Path("/r"), None) is not None:
        print("SELFTEST FAILED: an untokened row target was read from disk")
        return 1

    print("selftest OK (R1 fires and stays quiet when the tool is genuinely reachable, "
          "R2 fires, R3 fires on a guard that is missing, comment-only or bare, R4 fires on a "
          "missing catch-up AND "
          "on one -Check cannot verify while staying quiet on a repeating task and reading code, "
          "R4 and R5 demand the live value compared as a DURATION and reject a string or a "
          "constant compared with itself, R5 fires on an interval -Check cannot verify, R6 fires "
          "on a -Check that never asks whether a trigger can fire, scope holds for either quote style and "
          "FAILS CLOSED on a file that registers with no readable $taskName, discovery recurses, and "
          "a delegating registrar answers R1, R2 and its schedule while _registrar.ps1 answers R3-R6, "
          "R7 fires on a status file the brief never reads and not on one it does, "
          "R8 fires on a shim or preflight that resolves python itself, never on _pyshim.ps1's, "
          "and a tasks.json row answers R1, its schedule and R7 while a broken values file is BLIND)")
    return 0


VALUES = "tasks.json"
#: the two tokens register-tasks.ps1 expands in a row's strings
_TOKEN_RE = re.compile(r"^\{(root|kit)\}[\\/]")


def row_target(row: dict) -> str:
    """What a row runs: its payload, else its python_script ('' when neither)."""
    return str(row.get("payload") or row.get("python_script") or "")


def audit_row(row: dict, resolve=None, reader: str | None = None) -> list[str]:
    """R1, the schedule choice, R7 and R8 for one tasks.json row (see VALUES ROWS).

    `resolve(target) -> str | None` reads the script a row runs ('{root}\\scripts\\x.py',
    '{kit}\\x.ps1'); `reader` is the --reader's text (None = R7 not checked here).
    """
    task = row.get("task_name")
    if not isinstance(task, str) or not task:
        return [f"{VALUES}: a row has no task_name -- it registers nothing nameable: {str(row)[:80]}"]
    name = f"{VALUES}:{task}"
    target = row_target(row)
    if not target:
        return [f"{name}: neither payload nor python_script -- cannot tell what it runs"]
    problems: list[str] = []
    desc = row.get("description")
    target_text = resolve(target) if resolve is not None else None
    if not isinstance(desc, str) or not desc.strip():
        problems.append(f"{name}: registers '{target}' with no description; the task registry "
                        f"shows an operator a blank")
    else:
        # reachable = every OTHER value of the row (never the description vouching for itself)
        # plus the CODE of the script it runs -- the R1 rule a registrar file answered
        reachable = " ".join(str(v) for k, v in row.items() if k != "description" and not k.startswith("_"))
        if target_text:
            reachable += "\n" + _code_only(target_text)
        for ref in sorted(set(FILEREF_RE.findall(desc))):
            if ref not in reachable:
                problems.append(f"{name}: runs '{target}' but its description names '{ref}', which "
                                f"neither the row nor '{target}' references")
    if not row.get("logon_delay") and not row.get("repetition"):
        problems.append(f"{name}: neither logon_delay nor repetition -- a task that fires once a day "
                        f"or less needs logon_delay (the R4 logon catch-up), a repeating one needs "
                        f"repetition (R5).")
    status = row.get("status_file")
    if status and reader is not None and str(status) not in reader:
        problems.append(f"{name}: R7 status file {status} has no reader -- _registrar.ps1 claims "
                        f"{READER} reads it; add a formatter there (or drop status_file)")
    problems.extend(audit_interpreter(name, "", target, target_text))
    return problems


def resolve_row_target(target: str, repo: pathlib.Path, kit_scripts: pathlib.Path | None) -> str | None:
    """A row's '{root}\\..' / '{kit}\\..' path read from disk; None when unreadable or untokened."""
    m = _TOKEN_RE.match(target)
    if not m:
        return None
    base = repo if m.group(1) == "root" else kit_scripts
    if base is None:
        return None
    try:
        return target_path(base, target[m.end():]).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def select_registrars(paths: list[str]) -> list[str]:
    """The registrars among `paths` (POSIX, relative), at any depth, by file name."""
    return sorted(p for p in paths
                  if p and fnmatch.fnmatchcase(pathlib.PurePosixPath(p).name, REGISTRAR_GLOB))


def target_path(root, target: str):
    """A Join-Path target as written in PowerShell ('docker-maint\\x.ps1') under `root`."""
    return root.joinpath(*[part for part in re.split(r"[\\/]", target) if part])


def list_tracked(root: pathlib.Path) -> list[str]:
    """Every path under `root` from git's INDEX -- never a filesystem walk, which would see
    a session's untracked files that CI never will. Raises when git cannot answer."""
    r = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", "."],
                       capture_output=True, check=False)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.decode("utf-8", errors="replace").strip()
                           or f"git ls-files exited {r.returncode}")
    return [p for p in r.stdout.decode("utf-8", errors="replace").split("\0") if p]


def list_registrars(root: pathlib.Path) -> list[str]:
    """Registrar paths under `root`, tracked (list_tracked)."""
    return select_registrars(list_tracked(root))


def select_values(paths: list[str]) -> list[str]:
    """The tasks.json values files among `paths`, at any depth."""
    return sorted(p for p in paths if pathlib.PurePosixPath(p).name == VALUES)


def audit_values(rel: str, text: str, resolve_for, reader: str | None) -> tuple[list[str], list[str], int]:
    """(problems, blind, rows checked) for one tracked tasks.json.

    `resolve_for(repo) -> resolve(target)`: the reader of a row's script under that repo root. A
    file that does not parse, or holds no rows, is BLIND -- never "0 tasks, clean"."""
    try:
        doc = json.loads(text)
    except ValueError as e:
        return [], [f"{rel}: does not parse as JSON ({e}) -- its tasks were not checked"], 0
    rows = doc.get("tasks") if isinstance(doc, dict) else None
    if not isinstance(rows, list) or not rows:
        return [], [f"{rel}: no non-empty \"tasks\" list -- nothing in it was checked"], 0
    resolve = resolve_for(str(doc.get("root", "..")))
    problems: list[str] = []
    names = [r.get("task_name") for r in rows if isinstance(r, dict)]
    for dup in sorted({n for n in names if n and names.count(n) > 1}):
        problems.append(f"{rel}: task_name '{dup}' is declared twice -- whichever row ran last decides what fires")
    for r in rows:
        if not isinstance(r, dict):
            problems.append(f"{rel}: a row is not an object: {str(r)[:60]}")
            continue
        problems.extend(audit_row(r, resolve, reader))
    return problems, [], len(rows)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Every task registrar and values row describes what it registers.")
    ap.add_argument("--root", default="scripts",
                    help="the consumer directory whose TRACKED register-*.ps1 and tasks.json are read (default: scripts)")
    ap.add_argument("--reader", help="the consumer's status reader (its session brief source): R7 checks every "
                                      "declared status file is named in it; omitted = R7 not checked, said so")
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args(argv)
    if a.selftest:
        return selftest()
    SCRIPTS = pathlib.Path(a.root).resolve()

    # EXIT 2 = DID NOT FINISH LOOKING, distinct from 1 = findings. A crashed or empty discovery
    # used to exit 1, the same code as "a registrar is wrong".
    try:
        tracked = list_tracked(SCRIPTS)
    except (OSError, RuntimeError) as e:
        print(f"lint_registrars: CANNOT LIST registrars via git ls-files ({e}) -- nothing was "
              f"checked", file=sys.stderr)
        return 2
    rels, values = select_registrars(tracked), select_values(tracked)
    if not rels and not values:
        # A linter that finds nothing to lint must say so. Reporting "clean" over an empty set is
        # how a check survives its own subject being moved.
        print(f"lint_registrars: NO tracked {REGISTRAR_GLOB} or {VALUES} under {a.root} -- nothing "
              f"was checked", file=sys.stderr)
        return 2

    def resolve(target: str) -> str | None:
        try:
            return target_path(SCRIPTS, target).read_text(encoding="utf-8", errors="replace")
        except OSError:
            return None

    problems: list[str] = []
    blind: list[str] = []
    delegating: list[str] = []
    checked = 0
    reader: str | None = None
    if a.reader:
        try:
            reader = pathlib.Path(a.reader).read_text(encoding="utf-8", errors="replace")
        except OSError as e:
            blind.append(f"{a.reader}: the --reader cannot be read here ({e}) -- R7 was not checked")
    else:
        print("lint_registrars: no --reader -- R7 (every status file has a reader) NOT checked", file=sys.stderr)
    for rel in rels:
        try:
            text = (SCRIPTS / rel).read_text(encoding="utf-8", errors="replace")
        except OSError as e:
            # Tracked but unreadable is not "not a registrar" -- it is a file this run did not see.
            blind.append(f"{rel}: tracked but unreadable here ({e})")
            continue
        if TASKNAME_RE.search(text) or REGISTERS_RE.search(_code_only(text, trailing=False)):
            checked += 1
        problems.extend(audit_text(rel, text, resolve))
        if reader is not None:
            problems.extend(audit_status_readers(rel, text, reader))
        if TASKNAME_RE.search(text) and _delegated_call(_code_only(text)) is not None:
            delegating.append(rel)

    # VALUES ROWS: each one delegates (register-tasks.ps1 -> Invoke-TaskRegistrar).
    kit_scripts: pathlib.Path | None = KIT_SCRIPTS
    kit_err = ""

    def resolve_for(root_rel: str):
        def _resolve(target: str) -> str | None:
            if target.startswith("{kit}") and kit_scripts is None:
                return None
            return resolve_row_target(target, (SCRIPTS / vrel).parent / root_rel, kit_scripts)
        return _resolve

    for vrel in values:
        try:
            vtext = (SCRIPTS / vrel).read_text(encoding="utf-8", errors="replace")
        except OSError as e:
            blind.append(f"{vrel}: tracked but unreadable here ({e})")
            continue
        vp, vb, n = audit_values(vrel, vtext, resolve_for, reader)
        if kit_scripts is None and "{kit}" in vtext:
            vb = vb + [f"{vrel}: rows run mcp-kit scripts and the pinned kit cannot be read ({kit_err}) "
                       f"-- their R1/R8 were judged without the script they run"]
        problems.extend(vp)
        blind.extend(vb)
        checked += n
        delegating.extend(f"{vrel}:row" for _ in range(n))

    # THE SHARED BODY, read once. Every delegating registrar's R3-R6 verdict is this one.
    if delegating:
        try:
            helper = _helper_path().read_text(encoding="utf-8", errors="replace")
        except OSError as e:
            blind.append(f"{HELPER}: {len(delegating)} registrar(s) delegate to it and it cannot be "
                         f"read here ({e}) -- their R3-R6 were not checked")
        else:
            problems.extend(audit_helper(helper))

    if problems:
        print(f"lint_registrars: {len(problems)} problem(s) across {checked} task registrar(s)")
        for p in problems:
            print(f"  {p}")
    if blind:
        print(f"lint_registrars: BLIND to {len(blind)} tracked registrar(s) -- not a pass",
              file=sys.stderr)
        for b in blind:
            print(f"  {b}", file=sys.stderr)
        return 2
    if problems:
        return 1

    print(f"lint_registrars: OK -- {checked} task registrar(s) describe what they register"
          f" ({len(delegating)} via {HELPER}, audited once)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
