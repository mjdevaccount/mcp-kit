#!/usr/bin/env python
"""Do the Gateway.Front tests CATCH the bugs they were written for? Break the code and see.

WHY THIS EXISTS. The 2026-11-14 pre-merge review of the self-refreshing front (feat/gateway-
self-refresh) found ten defects, and the fix for each came with a test. A test that passes on the
fixed code proves nothing on its own: it may pass on the BROKEN code too (it did, once, in this
very change -- the first session-close test with a real child passed with the fix reverted,
because a real process rarely loses the race it was written for). So each fix is re-broken here,
one at a time, by a named textual mutation of the source, and the tests that claim to pin it
must FAIL. A mutant that survives is a finding: the fix is unpinned.

Integrate-before-write: Stryker.NET does C# mutation testing, but it mutates operators at random
across the whole assembly (hours, mostly noise) and cannot express "revert THIS fix". The point
here is the opposite -- a short list of REGRESSIONS we already know the shape of.

Usage
-----
    python scripts/gateway_front_mutants.py                 # every mutant
    python scripts/gateway_front_mutants.py --only probation-off,deep-json
    python scripts/gateway_front_mutants.py --list
    python scripts/gateway_front_mutants.py --selftest      # the harness itself, no dotnet

Each mutant edits ONE file in place and ALWAYS restores its exact bytes (finally), then runs
`dotnet test Tests/Gateway.Front.Tests --filter <its tests>`. A mutant is KILLED only on evidence a
test failed (the run's summary, Failed > 0); a build that broke for ANY reason, or a run with no
test summary, is INVALID -- it measured nothing (classify()). Exit: 0 = every mutant killed by a
failing test, 1 = at least one survived (or the unmutated baseline is red), 2 = could not measure
(a snippet no longer matches the source, or a run was INVALID) -- never a pass.
Do not run it beside another build or test run of this solution: they lock each other's DLLs.
"""

from __future__ import annotations

import argparse
import dataclasses
import pathlib
import re
import subprocess
import sys
import tempfile
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = ROOT / "Gateway.Front"
TESTS = ROOT / "Tests" / "Gateway.Front.Tests"


@dataclasses.dataclass(frozen=True)
class Mutant:
    name: str
    finding: str
    file: str
    old: str
    new: str
    tests: tuple[str, ...]
    # "dotnet": `file` is under Gateway.Front/ and `tests` filter `dotnet test` (the only runner).
    runner: str = "dotnet"


def source(m: Mutant) -> pathlib.Path:
    # A dotnet mutant of the TEST harness itself (Tests/...) names its file from the repo root.
    return SRC / m.file if m.runner == "dotnet" and not m.file.startswith("Tests/") else ROOT / m.file


MUTANTS: tuple[Mutant, ...] = (
    Mutant("prune-throws", "1: PruneDead must never throw (Access denied on a protected pid)",
           "FrontStateFile.cs",
           "            // ArgumentException: no such pid. Win32Exception (Access denied) / InvalidOperation\n"
           "            // (exited between the calls): not a front of ours either way.\n"
           "            return false;",
           "            throw;",
           ("A_leftover_file_named_for_a_protected_pid_is_pruned_not_thrown",)),
    Mutant("handshake-no-tools-probe", "2: a new build must LIST tools before the switch",
           "Relay.Swap.cs",
           "        if (list[\"result\"]?[\"tools\"] is not JsonArray { Count: > 0 })",
           "        if (false)",
           ("A_bad_new_build_is_refused_BEFORE_the_switch",)),
    Mutant("probation-off", "2: a build that dies on probation sends the session back",
           "Relay.Children.cs",
           "if (p is not null && p.Fresh == c && now < p.Until)",
           "if (false && p is not null)",
           ("ProbationTests",)),
    Mutant("bad-build-retried", "2: a bad build is not retried until current.txt changes",
           "Relay.Swap.cs",
           "var changed = reading.Error is null && reading.Stamp != served && reading.Stamp != bad;",
           "var changed = reading.Error is null && reading.Stamp != served;",
           ("A_build_that_dies_on_probation_sends_the_session_back_to_the_still_running_old_child",)),
    Mutant("probation-fallback-unproven", "2: a re-registration on probation keeps the PROVEN build as the way back",
           "Relay.Swap.cs",
           "probation = _probation is { } prev && !prev.Fresh.Gone.Task.IsCompleted && prev.Fresh == old",
           "probation = false && _probation is { } prev",
           ("A_second_registration_during_probation_keeps_the_last_PROVEN_build_as_the_way_back",)),
    Mutant("eof-waits-dispatcher", "3: EOF exits promptly; nothing awaits routing on the way out",
           "Relay.cs",
           "await Task.WhenAny(dispatcher, Delay(_opt.ShutdownFlush)).ConfigureAwait(false);",
           "await dispatcher.ConfigureAwait(false);",
           ("Session_close_while_routing_is_stuck_on_a_child_that_stopped_reading_exits_within_a_second",
            "Session_close_while_a_new_child_hangs_in_its_handshake_exits_within_a_second",
            "Session_close_with_no_child_and_a_parked_request_exits_within_a_second")),
    Mutant("cancel-never-released", "4: a cancelled id leaves Pending after the grace",
           "Relay.Client.cs",
           "released = target.Pending.Remove(rk);",
           "released = false;",
           ("A_cancelled_call_is_released_from_its_child_after_the_grace_and_a_late_answer_is_dropped",)),
    Mutant("swap-no-catch-all", "6: any exception in a swap (env factory included) is a FAILED swap, recorded",
           "Relay.Swap.cs",
           "            catch (Exception ex) when (!(ex is OperationCanceledException && (ct.IsCancellationRequested || _shutdown)))",
           "            catch (OperationCanceledException ex) when (!(ct.IsCancellationRequested || _shutdown))",
           ("The_env_factory_throwing_is_a_failed_swap_and_the_watcher_keeps_working",)),
    # Review 2026-11-14 (second): the mutant above was once named watcher-no-catch-all, but it
    # edits SwapAsync's catch -- WatchAsync's own catch-all, the one that keeps EVERY future swap
    # alive, had no mutant and no test that reached it.
    Mutant("watcher-no-catch-all", "R2-5a: the watcher survives an exception nothing in a tick is known to throw",
           "Relay.Swap.cs",
           "            catch (Exception ex)\n            {\n                _log(\"watcher error (\"",
           "            catch (TimeoutException ex)\n            {\n                _log(\"watcher error (\"",
           ("An_unexpected_exception_in_a_watcher_tick_is_counted_and_the_watcher_keeps_swapping",)),
    Mutant("heartbeat-frozen", "R2-5b: watcher_tick ADVANCES with every tick of the watcher",
           "Relay.Swap.cs",
           "lock (_lock) _state.WatcherTick = now;",
           "lock (_lock) _state.WatcherTick ??= now;",
           ("The_watcher_heartbeat_ADVANCES_while_it_runs_and_STOPS_when_the_watcher_is_stuck",)),
    Mutant("hung-write-unbounded", "R2-1: a write to a child that stopped reading is bounded; the child is killed",
           "Relay.cs",
           "            if (running >= _opt.ChildWriteTimeout)\n",
           "            if (running >= TimeSpan.MaxValue)\n",
           ("A_hung_REAL_old_child_does_not_wedge_the_swap_its_call_gets_an_error_and_it_is_killed",
            "A_hung_in_process_old_child_does_not_wedge_the_swap")),
    Mutant("switch-uses-snapshot", "R2-2: the switch replaces the child serving NOW, not the pre-handshake snapshot",
           "Relay.Swap.cs",
           "                            old = _active;\n                            Commit(",
           "                            Commit(",
           ("A_probation_death_during_the_next_handshake_keeps_the_REVIVED_child_as_the_way_back",
            "A_child_revived_during_the_next_handshake_is_drained_and_closed_after_that_probation_never_orphaned")),
    Mutant("eof-waits-hung-child", "R2-7a: session close kills a child that stopped reading, never waits its grace",
           "Relay.Swap.cs",
           "if (Volatile.Read(ref c.WritesInFlight) > 0 || c.InputBroken)",
           "if (Volatile.Read(ref c.WritesInFlight) < 0 && c.InputBroken)",
           ("Session_close_with_a_hung_REAL_child_kills_it_and_exits_promptly_not_after_the_exit_grace",)),
    Mutant("handshake-no-catch-up", "R2-7b: what the session sent DURING a handshake reaches the new child before it serves",
           "Relay.Swap.cs",
           "behind = (_initParams is not null && !sentInit) || (_initializedSeen && !sentInitialized);",
           "behind = false;",
           ("Notifications_initialized_sent_DURING_a_swap_handshake_reaches_the_new_child_before_it_serves",)),
    Mutant("registered-arms-gate", "R2-7c: no spawn kind -- a registered swap included -- arms a session launched unarmed",
           "ChildEnvironment.cs",
           "var baseline = _gateBaseline.GetValueOrDefault(name);",
           "var baseline = kind == SpawnKind.Registered ? scope : _gateBaseline.GetValueOrDefault(name);",
           ("A_session_launched_UNARMED_is_never_armed_by_any_spawn",)),
    Mutant("persist-throws", "1/6: telemetry must never abort the session",
           "Relay.cs",
           "            _log(\"state not written (\" + ex.GetType().Name + \"); the session is unaffected\");",
           "            throw new InvalidOperationException(\"persist\", ex);",
           ("A_state_sink_that_throws_never_reaches_the_session",)),
    Mutant("non-json-forwarded", "9: non-JSON child stdout is dropped, never forwarded",
           "Relay.Children.cs",
           "            _log(\"dropped a \" + line.Length + \"-char non-JSON line from child pid \" + c.Conn.Pid);\n            return;",
           "            _log(\"dropped a \" + line.Length + \"-char non-JSON line from child pid \" + c.Conn.Pid);\n            await WriteClientAsync(line).ConfigureAwait(false);\n            return;",
           ("Non_JSON_child_stdout_is_dropped_and_logged_never_forwarded",)),
    Mutant("deep-json-default-depth", "9: a request nested deeper than 64 still gets an owner",
           "Relay.cs",
           "internal static readonly JsonDocumentOptions ParseOptions = new() { MaxDepth = 4096 };",
           "internal static readonly JsonDocumentOptions ParseOptions = new() { };",
           ("A_request_nested_deeper_than_64_levels_is_still_routed_and_answered",)),
    Mutant("child-cancel-not-rewritten", "9: a child's notifications/cancelled carries the gwf-N id",
           "Relay.Children.cs",
           "            prms[\"requestId\"] = JsonNode.Parse(frontKey);",
           "            _ = prms;",
           ("Child_requests_get_unique_ids_answers_find_their_way_back_and_child_cancels_carry_the_rewritten_id",)),
    Mutant("gate-widened", "10: EDGEOPS_MUTATE is never armed beyond its launch baseline",
           "ChildEnvironment.cs",
           "if (IsArmed(baseline) && IsArmed(scope))",
           "if (IsArmed(scope))",
           ("A_session_launched_UNARMED_is_never_armed_by_any_spawn",)),
    Mutant("gate-not-disarmed", "10: EDGEOPS_MUTATE is disarmed once removed from the scope",
           "ChildEnvironment.cs",
           "if (IsArmed(baseline) && IsArmed(scope))",
           "if (IsArmed(baseline))",
           ("A_gate_is_DISARMED_by_the_next_spawn_once_removed_from_the_scope",
            "A_session_launched_ARMED_stays_armed_across_a_registered_swap_while_the_scope_is_armed")),
    Mutant("pointer-read-share-read", "stress: a front's poll must never refuse register.ps1's write",
           "GatewayPointer.cs",
           "FileShare.ReadWrite | FileShare.Delete))",
           "FileShare.Read))",
           ("The_pointer_is_read_with_full_sharing",)),
    Mutant("shutdown-waits-exited-only", "3: session close does not wait on an Exited a disposed Process never raises",
           "Relay.Swap.cs",
           "static Task Done(Child c) => Task.WhenAny(c.Conn.Exited, c.Gone.Task);",
           "static Task Done(Child c) => c.Conn.Exited;",
           ("Session_close_does_not_wait_for_an_Exited_event_a_disposed_child_never_raises",)),
    # Review 2026-11-14 (third).
    Mutant("no-child-retries-refused-first", "R3-1: with NO child the PROVEN build is respawned before a refused registration",
           "Relay.Swap.cs",
           "if (noChild && (proven || !changed))",
           "if (noChild && !changed)",
           ("ConvergeTests",)),
    Mutant("proven-missing-silent", "R3-1: a proven build gone from disk is said in the state file, never looped on",
           "Relay.Swap.cs",
           "            NoteProvenMissing(target);\n",
           "",
           ("State8_a_proven_build_whose_files_are_gone",)),
    Mutant("write-clock-from-queue", "R3-4: the write timeout counts only time IN the pipe, not time queued",
           "Relay.cs",
           "var running = c.Conn.WriteRunningFor;",
           "var running = (TimeSpan?)_time.GetElapsedTime(queued);",
           ("A_write_queued_behind_a_slow_but_moving_one_is_not_a_hang",)),
    Mutant("pipes-on-pool", "R3-4: child pipes are served by dedicated threads, never parked pool threads",
           "ChildConnection.cs",
           "            new Thread(() =>\n"
           "            {\n"
           "                // NOTHING may escape a dedicated thread: an unhandled exception there ends the process.\n"
           "                try { body(); } catch (Exception) { }\n"
           "            }) { IsBackground = true, Name = \"gwf-child-\" + Pid + \"-\" + pipe }.Start();",
           "            ThreadPool.QueueUserWorkItem(_ =>\n"
           "            {\n"
           "                try { body(); } catch (Exception) { }\n"
           "            });",
           ("No_pool_thread_is_parked_on_a_pipe_while_children_sit_idle",)),
    Mutant("drain-cancel-in-line", "R3-5: a cancel to a DRAINING child never holds routing to the active one",
           "Relay.Client.cs",
           "        if (active) await TryWriteChildAsync(target, line, null, ct).ConfigureAwait(false);\n        else WriteAside(target, line);",
           "        _ = active;\n        await TryWriteChildAsync(target, line, null, ct).ConfigureAwait(false);",
           ("A_cancel_to_a_hung_DRAINING_child_does_not_hold_calls_to_the_active_one",)),
    Mutant("roots-to-handshaking-child", "R3-6a: a child in its handshake receives nothing but the handshake",
           "Relay.Client.cs",
           "all = [.. _live.Where(x => x.Ready)];",
           "all = [.. _live];",
           ("A_child_receives_nothing_before_its_handshake",)),
    Mutant("commit-before-initialized", "R3-6b: a swap in the initialize/initialized window waits to PROBE the new build",
           "Relay.Swap.cs",
           "waitInitialized = !behind && sentInit && !_initializedSeen;",
           "waitInitialized = false;",
           ("A_swap_between_the_clients_initialize_and_initialized_still_proves_the_new_build_lists_tools",)),
    Mutant("persist-io-under-lock", "R3-6c: no state-file I/O under the relay's lock",
           "Relay.cs",
           "lock (_lock) snap = _state.Snapshot();\n",
           "lock (_lock) { snap = _state.Snapshot(); _sink.Write(snap); }\n",
           ("A_state_write_stalled_on_disk_holds_no_routing_and_no_lock",)),
    # Review 2026-11-14 (fourth).
    Mutant("proven-backoff-blocks-retry", "R4-1: proven respawns failing -- the refused registration still gets its own turn",
           "Relay.Swap.cs",
           "                if (!changed) return;\n            }\n            else",
           "                return;\n            }\n            else",
           ("State9_with_every_proven_respawn_failing",)),
    Mutant("dead-handshake-respawned", "R4-2: a session whose initialize died with its child spawns nothing until a new initialize",
           "Relay.Swap.cs",
           "if (noChild && initDead) return;",
           "if (noChild && initDead && !noChild) return;",
           ("State10_a_child_that_died_holding_the_sessions_unanswered_initialize",)),
    # CI run 43766942733 (2026-11-15): a respawn waited for a notifications/initialized that sat
    # PARKED (sent while no child served), and parked messages flush only after a switch.
    Mutant("parked-initialized-never-delivered", "the session's PARKED notifications/initialized reaches a respawn's handshake",
           "Relay.Swap.cs",
           "if (sentInit && !_initializedSeen && _parked.Count > 0 && _parked[0].Method == \"notifications/initialized\")",
           "if (false && sentInit && _parked.Count > 0)",
           ("State11_notifications_initialized_PARKED_while_no_child_serves",)),
    # A CI failure (2026-12-05): the stamp's time was read by PATH before the content was
    # opened, so a registration between the two made a stamp nobody wrote -- two swaps, an extra
    # child, for one registration. The mutant IS the earlier reader (time by path BEFORE the
    # open, no re-check), with the test seam at the same point: after the time, before the content.
    Mutant("pointer-time-by-path-before-open", "a reading's time and dll come from ONE registration",
           "GatewayPointer.cs",
           "            using (var fs = new FileStream(PointerPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))\n"
           "            {\n"
           "                DateTime Written() => File.GetLastWriteTimeUtc(fs.SafeFileHandle);\n"
           "                written = Written();\n"
           "                AfterTimeTaken?.Invoke();\n"
           "                using var sr = new StreamReader(fs, leaveOpen: true);\n"
           "                dll = sr.ReadToEnd().Trim();\n"
           "                if (Written() != written)\n"
           "                    return new PointerReading(null, default, \"pointer is being written; read again next poll\");\n"
           "            }\n",
           "            written = new FileInfo(PointerPath).LastWriteTimeUtc;\n"
           "            AfterTimeTaken?.Invoke();\n"
           "            using (var fs = new FileStream(PointerPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))\n"
           "            using (var sr = new StreamReader(fs))\n"
           "                dll = sr.ReadToEnd().Trim();\n",
           ("A_registration_landing_mid_poll_never_pairs", "A_write_in_place_landing_mid_poll_is_an_error")),
    # The same double stamp from the TEST side: the harness registered in place (content, then the
    # time). StarvationTests -- every test that registers -- must refuse it.
    Mutant("harness-register-in-place", "the harness registers in ONE whole-file step, as register.ps1 does",
           "Tests/Gateway.Front.Tests/Harness.cs",
           "                    File.WriteAllText(tmp, dll + \"\\n\");\n",
           "                    File.WriteAllText(pointer, dll + \"\\n\");\n"
           "                    File.SetLastWriteTimeUtc(pointer, writtenUtc);\n"
           "                    File.WriteAllText(tmp, dll + \"\\n\");\n",
           ("No_pool_thread_is_parked_on_a_pipe_while_children_sit_idle",)),
    # A review (2026-12-05): a watcher read of current.txt that failed was dropped without a
    # trace; a front that could never read its pointer looked like one with nothing to swap.
    Mutant("pointer-read-error-silent", "a failed pointer read is counted and dated in the state file",
           "Relay.Swap.cs",
           "        NotePointerRead(reading);\n",
           "",
           ("A_pointer_the_watcher_cannot_read_is_counted",)),
)


def apply(text: str, m: Mutant) -> str:
    """The mutated source, or ValueError when the snippet is not there exactly once (stale list)."""
    n = text.count(m.old)
    if n != 1:
        raise ValueError(f"{m.name}: snippet found {n} times in {m.file} (expected 1) -- the mutant list is stale")
    return text.replace(m.old, m.new)


_SUMMARY = re.compile(r"\b(?:Failed|Passed)!\s+-\s+Failed:\s+(\d+),\s+Passed:\s+(\d+),")
# Any MSBuild/compiler error: a build that broke measured nothing, whatever broke it.
_BUILD_ERROR = re.compile(r"\berror (?:CS|MSB|NU|NETSDK)\d+|\bBuild FAILED\b")


def classify(rc: int, log: str) -> str:
    """KILLED / SURVIVED / INVALID for one mutant's `dotnet test` run.

    KILLED needs EVIDENCE that a test failed: the run's own summary with Failed > 0. The first cut
    read any nonzero exit without `error CS` as killed, and MSB3021/MSB3027 (a DLL held by another
    run) were reported KILLED with zero tests run (review 2026-11-14). SURVIVED needs the opposite
    evidence: exit 0 AND a summary with tests run and none failed. Everything else -- any build
    error, a crashed test host, a summary that contradicts the exit code -- is INVALID: the run
    did not measure the mutant, which is a harness error, never a verdict on the tests.
    """
    if _BUILD_ERROR.search(log):
        return "INVALID"
    runs = [(int(f), int(p)) for f, p in _SUMMARY.findall(log)]
    if not runs:
        return "INVALID"
    failed = sum(f for f, _ in runs)
    ran = sum(f + p for f, p in runs)
    if rc != 0 and failed > 0:
        return "KILLED"
    if rc == 0 and failed == 0 and ran > 0:
        return "SURVIVED"
    return "INVALID"


def measure(m: Mutant, extra: list[str], log: pathlib.Path) -> str:
    rc = dotnet_test(m.tests, extra, log)
    return classify(rc, log.read_text(encoding="utf-8", errors="replace"))


def dotnet_test(tests: tuple[str, ...], extra: list[str], log: pathlib.Path) -> int:
    flt = "|".join(f"FullyQualifiedName~{t}" for t in tests)
    cmd = ["dotnet", "test", str(TESTS), "-c", "Release", "--nologo", "--filter", flt, *extra]
    with log.open("w", encoding="utf-8") as fh:
        return subprocess.run(cmd, stdout=fh, stderr=subprocess.STDOUT, cwd=ROOT, check=False).returncode


def run(mutants: list[Mutant], extra: list[str]) -> int:
    # Under the test project's bin/ (gitignored), never the shared %TEMP% top level: other repos'
    # tests enumerate that (another repo's suite once broke on gateway test dirs there).
    (TESTS / "bin").mkdir(exist_ok=True)
    logs = pathlib.Path(tempfile.mkdtemp(prefix="gwf-mutants-", dir=TESTS / "bin"))
    # Every snippet must match BEFORE anything is touched: a stale list is exit 2, not a survivor.
    try:
        for m in mutants:
            apply(source(m).read_text(encoding="utf-8"), m)
    except ValueError as e:
        print(f"gateway-front-mutants: CANNOT RUN -- {e}")
        return 2
    every = tuple(sorted({t for m in mutants if m.runner == "dotnet" for t in m.tests}))
    baselines = []
    if every:
        rc = dotnet_test(every, extra, logs / "baseline.log")
        baselines.append((classify(rc, (logs / "baseline.log").read_text(encoding="utf-8", errors="replace")), logs / "baseline.log"))
    for base, log in baselines:
        if base == "INVALID":
            print(f"gateway-front-mutants: HARNESS ERROR -- the baseline run measured nothing ({log})")
            return 2
        if base != "SURVIVED":
            print(f"gateway-front-mutants: BASELINE RED -- the unmutated tests fail ({log}); nothing measured")
            return 1
    survivors, invalid = [], []
    for m in mutants:
        path = source(m)
        original = path.read_bytes()
        t0 = time.monotonic()
        try:
            # Snippets are written with \n; a CRLF checkout must still match (restored byte-exact).
            path.write_bytes(apply(original.decode("utf-8").replace("\r\n", "\n"), m).encode("utf-8"))
            verdict = measure(m, extra, logs / f"{m.name}.log")
        finally:
            path.write_bytes(original)
        if verdict == "SURVIVED":
            survivors.append(m)
        elif verdict == "INVALID":
            invalid.append(m)
        print(f"  {verdict:8} {m.name:28} ({time.monotonic() - t0:4.0f}s) finding {m.finding}")
    restored = all(apply(source(m).read_text(encoding="utf-8"), m) for m in mutants)
    # The bin/ now holds the LAST MUTANT's build: a later `dotnet test --no-build` (or a stress loop)
    # would test broken code and blame the tests (it did, 2026-11-14). Rebuild from the restored source.
    rebuilt = subprocess.run(["dotnet", "build", str(TESTS), "-c", "Release", "--nologo", "-v", "q", *extra],
                             cwd=ROOT, capture_output=True, check=False).returncode == 0
    if not rebuilt:
        print("gateway-front-mutants: REBUILD of the restored source FAILED -- bin/ may hold a mutant build")
        return 2
    killed = len(mutants) - len(survivors) - len(invalid)
    print(f"gateway-front-mutants: {killed} of {len(mutants)} killed by a failing test, {len(survivors)} survived, "
          f"{len(invalid)} INVALID (run measured nothing); sources restored: {restored}; logs {logs}")
    # A survivor is a finding about the TESTS (1). An invalid run is a finding about the HARNESS or
    # the machine (2): it must not read as a kill, and it is not a survivor either.
    return 1 if survivors else 2 if invalid else 0


def selftest() -> list[str]:
    f = []
    m = Mutant("x", "-", "f", "a = 1;", "a = 2;", ("T",))
    if apply("b; a = 1; c", m) != "b; a = 2; c":
        f.append("apply did not replace the snippet")
    for text in ("no snippet here", "a = 1; a = 1;"):
        try:
            apply(text, m)
            f.append(f"apply accepted a snippet present {text.count(m.old)} times")
        except ValueError:
            pass
    # classify(): KILLED needs a TEST to have failed; a build that broke for any reason (a compile
    # error, MSB3027 because another run holds a DLL) measured nothing, in either direction.
    summary = "Failed!  - Failed:     {f}, Passed:    {p}, Skipped:     0, Total:    {t}, Duration: 3 s - x.dll (net10.0)"
    msb_lock = ("C:\\x\\Microsoft.Common.CurrentVersion.targets(5034,5): error MSB3027: Could not copy "
                "\"obj\\Release\\Mcp.Gateway.Front.dll\" to \"bin\\Mcp.Gateway.Front.dll\". Exceeded retry count of 10. "
                "The file is locked by: \"testhost (1234)\"\nBuild FAILED.\n")
    cases = [
        ("a test failed", 1, "  Failed X [12 ms]\n" + summary.format(f=2, p=5, t=7), "KILLED"),
        ("all tests passed", 0, summary.replace("Failed!", "Passed!").format(f=0, p=7, t=7), "SURVIVED"),
        ("MSB3027 file lock, no test ran", 1, msb_lock, "INVALID"),
        ("MSB3021 access denied, no test ran", 1, "error MSB3021: Unable to copy file. Access to the path is denied.\n", "INVALID"),
        ("a compile error", 1, "Relay.cs(12,5): error CS1002: ; expected\nBuild FAILED.\n", "INVALID"),
        ("nonzero with no test summary (testhost crashed)", 1, "The active test run was aborted. Reason: Test host process crashed\n", "INVALID"),
        ("nonzero, summary says 0 failed", 1, summary.replace("Failed!", "Passed!").format(f=0, p=7, t=7), "INVALID"),
        ("a FAILED test beside a build error is still not trusted", 1, msb_lock + summary.format(f=1, p=6, t=7), "INVALID"),
        ("exit 0 with no summary measured nothing", 0, "Build succeeded.\n", "INVALID"),
    ]
    for label, rc, log, want in cases:
        got = classify(rc, log)
        if got != want:
            f.append(f"classify: {label}: {got}, expected {want}")
    names = [x.name for x in MUTANTS]
    if len(names) != len(set(names)):
        f.append("two mutants share a name")
    for x in MUTANTS:
        if x.old == x.new or not x.tests:
            f.append(f"{x.name}: a no-op mutant or one with no tests")
        if x.runner != "dotnet":
            f.append(f"{x.name}: unknown runner {x.runner}")
        if not source(x).exists():
            f.append(f"{x.name}: {x.file} does not exist")
        else:
            try:
                apply(source(x).read_text(encoding="utf-8"), x)
            except ValueError as e:
                f.append(str(e))
    return f


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default="")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("dotnet_args", nargs="*", help="passed to dotnet test, e.g. -p:Name=Value")
    a = ap.parse_args()
    if a.selftest:
        fails = selftest()
        for x in fails:
            print("  SELFTEST FAIL:", x)
        print(f"gateway-front-mutants: selftest {'FAILED' if fails else 'OK'} ({len(MUTANTS)} mutants match the source)")
        return 1 if fails else 0
    if a.list:
        for m in MUTANTS:
            print(f"{m.name:30} {m.file:30} {m.finding}")
        return 0
    chosen = [m for m in MUTANTS if not a.only or m.name in a.only.split(",")]
    if not chosen:
        print("gateway-front-mutants: --only matched no mutant")
        return 2
    return run(chosen, a.dotnet_args)


if __name__ == "__main__":
    sys.exit(main())
