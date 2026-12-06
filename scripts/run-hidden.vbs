' run-hidden.vbs — launch a PowerShell script with NO console window, ever.
'
' WHY THIS EXISTS: a scheduled task whose action is powershell.exe flashes a console window
' every run, even with -WindowStyle Hidden — the console host is created BEFORE PowerShell
' parses its arguments, so the flag only hides a window that already appeared. On a 2-minute
' task that is a visible flash every 2 minutes, forever.
'
' wscript.exe is a GUI-subsystem host: no console is ever allocated. WshShell.Run with
' window style 0 then starts PowerShell genuinely invisible. The third argument (True) waits
' for exit and propagates the exit code, so Task Scheduler's LastTaskResult stays meaningful.
'
' The S4U alternative ("run whether user logged on or not") also kills the window, but it
' breaks winget COM sources and anything touching the Windows credential manager in a
' non-interactive token. This wrapper keeps the task
' Interactive — same environment the scripts were tested in — and only removes the window.
'
' Usage (as a scheduled task action):
'   Execute:   wscript.exe
'   Arguments: //B //Nologo "C:\path\run-hidden.vbs" "C:\path\script.ps1"
'   or, naming the run (a shared payload): //B //Nologo "...\run-hidden.vbs" /run:my-task "...\run-python-task.ps1" -Script ...
' Extra arguments after the script path are passed through to the script.
'
' THE TASK'S TIME LIMIT REACHES THE PAYLOAD (2026-12-03). Task Scheduler's ExecutionTimeLimit
' terminates the process it STARTED -- this wscript -- and nothing under it. Measured on
' doc-rot-daily, 2026-12-02: LastTaskResult 267014 (terminated) at 13:45:01Z, and the sweep's
' status file written at 13:45:10Z, 9 s AFTER the kill, by the PowerShell payload that outlived
' it. So every limit on every task armed through this file was a guard that could not fire, and
' the task read "terminated" while its payload ran on unbounded (_native.ps1's
' Invoke-NativeBounded header records the same hole from the ssh side, 2026-11-04).
'
' THE FIX IS A WATCHDOG, because nothing here can act after its own death. Before running the
' payload this launcher starts run-hidden-watch.ps1 beside it (hidden, through Run -- see Main).
' The watchdog waits on this launcher's process handle. Two endings:
'   * the payload returns normally: the launcher writes the run's final record and exits with the
'     payload's code; the watchdog reads that record and exits. Nothing the payload left running
'     is touched -- that is unchanged behaviour.
'   * the launcher is killed (the limit, End-Task, a logoff): no final record, so the watchdog
'     terminates the payload tree and appends a row to %USERPROFILE%\.claude\task-runs\kills.jsonl
'     -- the audit row for an action taken with nobody watching.
' The watchdog is PowerShell, not a second copy of this file, because the first one was: a
' VBScript loop polling WMI, and in one of five real limit-kills a WMI query never returned and the
' payload ran on (2026-12-03). VBScript cannot bound a COM call; the watchdog's header says how it
' keeps WMI off its wait and kill path. A job object would do the second half in the kernel, but
' no scripting host can create one without compiling code at every launch.
'
' TELEMETRY. Every run writes %USERPROFILE%\.claude\task-runs\<payload>.json (overwritten, so it
' is bounded): start, end, elapsed seconds, and the exit code or "killed". task-registry-audit.ps1
' reads it against the task's own ExecutionTimeLimit and reports a run that was killed or that
' used most of its limit -- the slow drift toward the limit is visible BEFORE the first kill.
' A record that cannot be written never changes the payload's exit code.

Option Explicit

Dim sh, fso
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

' THE RUN NAME. Records and arming files are named after the payload's base name, unless the
' task names its run: `/run:<name>` (letters, digits, . _ -) before the payload. A shared runner
' (run-python-task.ps1) is the payload of many tasks, so without a name their records would
' overwrite each other and the audit would judge one task by another's run. Named arguments are
' not payload arguments: the payload and its arguments are the UNNAMED ones.
Dim args, runName
Set args = WScript.Arguments.Unnamed
If args.Count < 1 Then
  WScript.Quit 2
End If
runName = ""
If WScript.Arguments.Named.Exists("run") Then runName = CStr(WScript.Arguments.Named("run"))
If runName <> "" Then
  Dim rx
  Set rx = New RegExp
  rx.Pattern = "^[A-Za-z0-9._-]+$"
  If Not rx.Test(runName) Then WScript.Quit 2
End If

Main
WScript.Quit 0   ' not reached: Main quits with the payload's code

' ---------------------------------------------------------------------------------------------

Sub Main()
  Dim cmd, i, nonce, t0, rc, launched, watch, armed
  cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & args(0) & """"
  For i = 1 To args.Count - 1
    cmd = cmd & " """ & args(i) & """"
  Next

  ' The nonce names THIS run: the watchdog's arming file and the final record carry it, so the
  ' watchdog never mistakes another run's ending for this one's.
  Randomize
  nonce = CStr(CLng(Rnd * 2000000000)) & "-" & CStr(CLng(Timer * 1000))
  armed = RunsDir() & "\" & RunKey() & "." & nonce & ".watch"

  ' Run, NOT Exec, AND THAT IS THE WHOLE DIFFERENCE. Measured 2026-12-03 with a throwaway task
  ' and a 1-minute limit: the limit kill took this launcher AND a watchdog started with
  ' WshShell.Exec (CreateProcess: it stays in the task's job, which the scheduler terminates),
  ' while the payload started with WshShell.Run survived (ShellExecute: it breaks away from the
  ' job). The watchdog must outlive the job exactly as the payload does, so it is started the
  ' same way the payload is.
  t0 = Now
  WriteRun args(0), nonce, t0, Empty, "running", False
  watch = fso.GetParentFolderName(WScript.ScriptFullName) & "\run-hidden-watch.ps1"
  launched = False
  If fso.FileExists(watch) Then
    On Error Resume Next
    sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & watch & """ -Nonce """ & nonce & _
           """ -Payload """ & args(0) & """ -Run """ & RunKey() & """", 0, False
    launched = (Err.Number = 0)
    Err.Clear
    On Error GoTo 0
  End If
  rc = sh.Run(cmd, 0, True)

  ' A payload that finished before its watchdog armed was not guarded for its whole run, so a
  ' short wait for the arming file keeps `watched` honest without reading every fast task as
  ' unwatched. The final record is the stand-down signal; the watchdog exits on its own.
  If launched Then
    For i = 1 To 20
      If fso.FileExists(armed) Then Exit For
      WScript.Sleep 250
    Next
  End If
  ' THE FINAL RECORD IS THE STAND-DOWN SIGNAL, so a write that fails once (a lock, AV) must not
  ' read as a kill: without it the watchdog takes down what the payload deliberately left running.
  For i = 1 To 5
    If WriteRun(args(0), nonce, t0, Now, CStr(rc), fso.FileExists(armed)) Then Exit For
    WScript.Sleep 200
  Next
  WScript.Quit rc
End Sub

' ---------------------------------------------------------------------------------------------
' Records. Never fatal: a record that cannot be written must not change what the task reports.

Function RunKey()
  If runName <> "" Then
    RunKey = runName
  Else
    RunKey = fso.GetBaseName(args(0))
  End If
End Function

Function RunsDir()
  Dim d
  d = sh.ExpandEnvironmentStrings("%USERPROFILE%") & "\.claude"
  On Error Resume Next
  If Not fso.FolderExists(d) Then fso.CreateFolder d
  d = d & "\task-runs"
  If Not fso.FolderExists(d) Then fso.CreateFolder d
  RunsDir = d
End Function

Function Utc(t)
  Dim w, u
  Set w = CreateObject("WbemScripting.SWbemDateTime")
  w.SetVarDate t, True
  u = w.GetVarDate(False)
  Utc = Year(u) & "-" & Right("0" & Month(u), 2) & "-" & Right("0" & Day(u), 2) & "T" & _
        Right("0" & Hour(u), 2) & ":" & Right("0" & Minute(u), 2) & ":" & Right("0" & Second(u), 2) & "Z"
End Function

Function J(s)
  Dim i, c, o
  o = ""
  For i = 1 To Len(s)
    c = Mid(s, i, 1)
    If c = "\" Then
      o = o & "\\"
    ElseIf c = """" Then
      o = o & "\"""
    ElseIf AscW(c) < 32 Then
      o = o & "\u" & Right("000" & Hex(AscW(c)), 4)
    Else
      o = o & c
    End If
  Next
  J = """" & o & """"
End Function

Function WriteRun(payload, nonce, t0, t1, outcome, watched)
  Dim f, body, elapsed, ended
  WriteRun = False
  On Error Resume Next
  If IsEmpty(t1) Then
    elapsed = "null"
    ended = "null"
  Else
    elapsed = CStr(DateDiff("s", t0, t1))
    ended = J(Utc(t1))
  End If
  body = "{""payload"": " & J(payload) & ", ""run"": " & J(RunKey()) & ", ""nonce"": " & J(nonce) & ", ""started_at"": " & J(Utc(t0)) & _
         ", ""ended_at"": " & ended & ", ""elapsed_s"": " & elapsed & _
         ", ""outcome"": " & J(outcome) & ", ""watched"": " & LCase(CStr(watched)) & "}"
  Set f = fso.CreateTextFile(RunsDir() & "\" & RunKey() & ".json", True, False)
  f.WriteLine body
  f.Close
  WriteRun = (Err.Number = 0)
End Function
