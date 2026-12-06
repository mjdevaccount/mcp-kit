# _hookform.ps1 -- how a consumer's hook registrar writes and reads a settings.json hook entry (dot-source it).
# Tested by scripts/hookform-selftest.ps1 (CI, Windows PowerShell 5.1).
#
# EXEC FORM (2026-12-05). A hook written as one `command` string is SHELL form: Claude Code runs it
# through Git Bash, so every firing paid bash.exe before the interpreter (measured on one workstation,
# n=15: 118ms vs 65ms on scripts/.venv, 130ms vs 70ms on PATH python) -- and the guard fires on
# every tool call. `command` + `args` is spawned directly, no shell (code.claude.com/docs/en/hooks,
# "Exec form and shell form"). the registrar's `$...Cmd` strings stay the ONE written definition of each
# hook (hook_stdlib_check.py reads them); this splits one into the exec entry that is registered.
# NOT one process for the venv hooks: the base interpreter runs as the venv only with
# __PYVENV_LAUNCHER__ set (scripts/_pyshim.ps1 does that for the scheduled shims), and a hook entry
# has no env field, so the venv launcher stays: launcher + interpreter, where shell form was three.
function ConvertTo-ExecHook([string]$Line, [int]$Timeout = 0) {
    $tok = @([regex]::Matches($Line, '"([^"]*)"|(\S+)') | ForEach-Object {
        if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value } })
    $h = [ordered]@{ type = "command" }
    $h.command = $tok[0]
    $h.args = @($tok | Select-Object -Skip 1)
    if ($Timeout) { $h.timeout = $Timeout }
    [pscustomobject]$h
}
# ONE string per live entry, for -like detection and the -Check comparison, in either form. The form
# is part of it: a shell-form entry left from before exec form reads as drift, not as current.
function Format-Hook($h) {
    if ($h.PSObject.Properties.Name -contains "args") { return "exec: $($h.command) $(@($h.args) -join ' ')" }
    return "shell: $($h.command)"
}
