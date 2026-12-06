#!/usr/bin/env python3
"""gh_net -- `gh` over a network that blinks: the ONE retried read and the ONE namer of why gh failed.

WHY THIS EXISTS (2026-11-25). The hourly PR reconciler exited 2 on two scheduled runs in a row
(17:35Z `gh api user` timed out after 15 s, 18:35Z `net/http: TLS handshake timeout`) while five
armed PRs were open, and both times the brief read "PR-LAND: COULD NOT RUN (gh not authenticated:
...)". gh WAS authenticated: a hand run one minute later read 23 repos clean. Three defects, one
class, in four detectors (pr_reconcile, ci-schedule-audit, required-checks-audit, stack_scan):

  1. THE FIRST CALL OF THE RUN WAS NOT RETRIED. Each detector opens with one probe of GitHub and
     treats its failure as "could not look". pr_reconcile.gh_read already retried a slow READ
     (11-04: one 15 s timeout was a 38 h red line) -- and the probe did not go through it.
  2. A TRANSPORT FAILURE WAS NOT A SLOW REPLY. gh_read retried our own timeout and GitHub's
     502/503/504 only. A TLS handshake that timed out, a refused or reset connection, a DNS miss
     is the same blink one layer down, and it was returned on the first attempt.
  3. THE CAUSE WAS NAMED WRONG, by us and by gh. "gh not authenticated" sends the reader to
     `gh auth login`; the fix was to wait a minute. And `gh auth status` -- the probe two of the
     four used -- says it too: measured on gh 2.105.0 with the network cut (HTTPS_PROXY at a closed
     port) it prints "The token in keyring is invalid. To re-authenticate, run: gh auth refresh".
     So no detector here probes with `gh auth status`; `whoami()` asks `gh api user`, whose
     failure is Go's own transport error or GitHub's own HTTP status.

WHAT IT GIVES A DETECTOR:
  read(call, argv)   a READ, retried while it BLINKS (classify() below: network or gateway),
                     bounded by `waits`. A write is never sent through here: one that timed out may
                     have landed. A read that fails every attempt is returned with gh's own words
                     plus "on N attempt(s)".
  whoami(call)       the run's first call: `gh api user`, ridden through a blink of about a minute
                     (PROBE_WAITS: 4 attempts, 5 + 15 + 30 s apart) -> (login, "") or (None, why).
  why(err)           the could-not-look line: "network: ..." / "auth: ..." / "rate limit: ..." /
                     "GitHub gateway error ..." / "this machine: ..." / "gh failed ...", each carrying
                     gh's own words.

A gh.exe THAT NEVER RAN (2026-11-25 20:50Z). One ci-schedule-audit run wrote 96 rows `unqueried`,
quoting `gh api graphql -f: rc 3221225794`: 0xC0000142, STATUS_DLL_INIT_FAILED. Windows could not
start gh.exe; it printed nothing, so there were no words to classify and the read was returned on
its first attempt under a bare number. read() now names any NTSTATUS exit code that came with no
output ("this machine: ...", windows_ended()), and retries the one that means the process never
ran a line (NT_UNSTARTED): the call reached nobody, so asking again is safe. An interrupt
(0xC000013A) or a crash is named and NOT retried. Whether the 20:50Z condition would have cleared
inside a retry is NOT measured (one sighting, no event-log trace): the gain that is certain is the
name, and STATS says whether a retry ever rescues one.

  ride(fn)           the same retry for a READ that is NOT gh: `fn()` over urllib (Cloudflare's API,
                     the ops API, a provider's key probe), retried while it RAISES a blink --
                     url_blink(): no answer at all, or a gateway's 502/503/504/52x. Any other HTTP
                     status is an answer and is raised once. Same bounds, same STATS.

`call(argv)` is the caller's own gh runner (so its selftest stand-ins keep working) and returns a
tuple with the exit code FIRST and the error text LAST: (rc, out, err), or (rc, out) where `out`
holds stderr on a failure. The result comes back in the same shape.

THE RUN IS BOUNDED, NOT JUST THE CALL. A detector reads dozens of times under a Task Scheduler
TimeLimit (10 min on all four), and a task killed at its limit writes NO status -- worse than
"could not look". Two bounds, both per run (reset() starts one):
  * DRY_LIMIT. After that many reads IN A ROW have each spent every retry with no answer from
    GitHub between them, later reads get ONE attempt each until any call is answered again. One
    slow query, or one 502 twice, costs the NEXT read nothing (the first cut of this tripped after
    one and called it "the network was down": a regression of the 11-04 rule, and untrue of a 502).
  * A BUDGET in seconds (reset(budget_s=...)). late() is "" inside it and the reason in words
    past it; a detector's read wrapper returns that reason instead of asking, so the rows it could
    not reach say "not asked" and the status file is still written. This is what bounds the reads
    that used to sit outside this module (main_ci, 8 reads at a 60 s timeout).
ARITHMETIC, not a measurement, for pr-reconcile-hourly with GitHub hanging after the probe passed
(23 repos, 15 s timeout): 3 x 35 s, then 20 x 15 s = 405 s, then main-CI's first read (60 s) crosses
the 420 s budget and the rest are not asked: about 470 s of a 600 s limit. Before this module the
same outage was 23 x 35 s plus 8 x 120 s: killed, no status.

LIBRARY: the retry is tenacity (the caller's lock), stopped by attempt count and waited by
`wait_chain`. Checked and not used: pybreaker / circuitbreaker -- a breaker stops CALLING, and a
detector must still ask every repo once so each row carries its own reason; "stop RETRYING" is
one counter over tenacity's stop. Without tenacity `whoami()` refuses in words (the run is could-
not-look, naming the pip line) and `read()` makes one attempt and says the retry was not available.

TELEMETRY: STATS counts every retry, every read returned failed after a blink, and every read not
asked because the budget was spent. Each detector copies it into its status file as `gh_retries`;
the brief prints pr_reconcile's (session_handoff.format_prland: one quiet line when any is
non-zero), so a run that passed only because it rode a blink is visible, and so is a retry that
never fires. The other three detectors' copies are read by a person opening the status file.

A CALL'S TIMEOUT IS PRICED BY THE RUN, NOT GUESSED (2026-11-26). pr_reconcile gave every gh call
pr_autoland's 15 s -- the HOOK's number (3 calls inside a 60 s hook), not a scheduled task's. On a
loaded workstation (00:54Z, gh answering in 0.5 s at 17% CPU an hour later, measured) one repo's
`pr list` died at 15 s on both attempts and the run exited 2 incomplete. A bigger constant is not
the fix: it is wrong in the other direction on a hung network, and nothing says which one a run
is in. So a runner that opts in asks call_timeout(floor) per attempt:
  * PRICED: PRICE_X times the slowest call GitHub ANSWERED this run (read() times each one), never
    under the caller's floor. A run whose probe took 35 s gives its reads 90 s; one at 0.5 s keeps
    the floor.
  * BACKED OFF: an attempt after OUR OWN kill gets TIMEOUT_GROWTH times more (15 -> 30 -> 60 -> 90):
    a starved gh gets room on the retry it was going to get anyway.
  * BOUNDED: never over TIMEOUT_CEIL_S, and never past what is left of the run's budget (floor
    kept): a call started inside the budget ends by budget + floor.
ARITHMETIC for pr-reconcile-hourly (floor 15, budget 420, task limit 600). GitHub hanging after
a 0.5 s probe: 3 reads x (15 + 5 + 30) = 150 s, then DRY_LIMIT single attempts at 15 s until 420,
the rest not asked; the last call ends by 435 s. GitHub hanging AT the probe: 15+5+30+15+60+30+90 =
245 s, plus a <=15 s start check, then exit 2 in words. gh needing 35 s to answer anything: the
probe answers on its third attempt (60 s timeout) at 15+5+30+15+35 = 100 s, the reads get 90 s each,
and the ~9 READS that fit in the 320 s left are made -- 3 or 4 repos, each costing a GraphQL query,
its refs pages and an orphan check (review 835); the rest say "not asked". No constant reads 23
repos in 420 s at 35 s a call; that run is honestly incomplete, never killed and never misnamed.
WHICH ONE WAS IT. A read whose LAST attempt died on our own kill times `gh --version` once a run
(start_cost; 0.09 s idle and 0.8-1.8 s at 100% CPU here, measured 11-26 by this session and
review 835): over START_SLOW_S, or not at all, the line says "this machine: ..." -- the reader goes
to the box, not to GitHub's status page. Once a run: load that arrives after the check is not seen.
TELEMETRY: TIMING (slowest answered call, longest timeout given, attempts given more than their
floor) goes to pr_reconcile's status file as `gh_timing`; the brief prints one quiet line when a
timeout grew. COVERAGE: pr_reconcile only. The other gh detectors keep a fixed 45-90 s timeout
(ci-schedule-audit / required-checks-audit 45, main_ci / stack_scan 60, estate_plugins_check 90),
already over the 35 s seen; they read TIMING through read() but their runners do not ask for it.

Usage: gh_net.py --selftest
"""
from __future__ import annotations

import re
import ssl
import sys
import time
import urllib.error
from typing import Callable

try:
    import tenacity
except ImportError:  # named in whoami()'s answer, never a traceback at import
    tenacity = None

#: seconds between attempts. A read mid-run: one retry (the 11-04 rule). The run's first call:
#: three, so a blink of ~50 s (up to ~110 s when every attempt also runs to a 15 s timeout) passes.
READ_WAITS: tuple[float, ...] = (5.0,)
PROBE_WAITS: tuple[float, ...] = (5.0, 15.0, 30.0)
MISSING_DEP = "tenacity is not installed (install the caller's locked dependencies: `uv sync --locked`)"
#: swapped by a selftest so a stubbed blink costs no real seconds
SLEEP: Callable[[float], None] = time.sleep
#: reads in a row, each failed on a blink with no answer between, before retries stop
DRY_LIMIT = 3
#: seconds of a run a detector under a 10 min TimeLimit may spend before it stops asking
RUN_BUDGET_S = 420.0
#: swapped by a selftest to move time
CLOCK: Callable[[], float] = time.monotonic
STATS = {"retries": 0, "exhausted": 0, "not_asked": 0}
#: a call's timeout: PRICE_X x the slowest answered call this run, never under the caller's floor;
#: x TIMEOUT_GROWTH per kill of ours in the same read; never over TIMEOUT_CEIL_S (A CALL'S TIMEOUT
#: IS PRICED above). 3x: gh answered in 0.47-0.53 s over 9 calls here (2026-11-26), one run's
#: slowest is its own evidence of the load it is under, and 3x leaves a call two more of it.
PRICE_X = 3.0
TIMEOUT_GROWTH = 2.0
TIMEOUT_CEIL_S = 90.0
#: `gh --version` slower than this (0.09 s idle, 0.8-1.8 s at 100% CPU, measured 11-26) = the machine
START_SLOW_S = 5.0
#: what the run's timeouts were (status file `gh_timing`): grown = attempts given over their floor
TIMING = {"slowest_s": 0.0, "longest_timeout_s": 0, "grown": 0}
_STATE: dict = {"dry": 0, "t0": None, "budget": None, "kills": 0}

# The shapes below are pinned by LIVE (the selftest's table says which were captured, which built).
#: Go's url.Error -- `Get "https://api.github.com/user": net/http: TLS handshake timeout` -- and
#: gh's own DNS line. The request got NO answer: whatever words follow, it is the network. A gh
#: subcommand prefixes its own words (`failed to get runs: Get "...": EOF`), so the verb is matched
#: at the start of a line OR after ": " (anchored at the line start only, `gh run list` over a
#: blink read as `other` and was returned on its first attempt).
_NO_ANSWER = re.compile(r'(?m)(?:^|: )(?:Get|Post|Put|Patch|Delete|Head) "https?://[^"\s]+": |^error connecting to ')
#: a quoted URL, for words(): a long one is cut to its host so the CAUSE after it survives a limit
_URL = re.compile(r'"(https?://[^/"\s]+)[^"\s]*"')
_HTTP = re.compile(r"\bHTTP (\d{3})\b")
_AUTH = re.compile(r"gh auth (?:login|refresh)|not logged in|bad credentials", re.I)
_RATE = re.compile(r"rate limit", re.I)
#: our own kill: pr_autoland.run_gh says "TimeoutExpired: Command ... timed out after 15 seconds",
#: ci-schedule-audit._run drops the type name, held_pr_gates._gh keeps ONLY the type name
_TIMEOUT = re.compile(r"^TimeoutExpired\b|timed out after \d+(?:\.\d+)? seconds|^gh timed out\b")
#: a failure AFTER the request line (a body read) carries no url.Error prefix: Go's net vocabulary
_NET_WORDS = re.compile(r"net/http: |\bdial tcp\b|\b(?:read|write) tcp\b|i/o timeout|connection (?:reset|refused)"
                        r"|forcibly closed|TLS handshake|no such host|unexpected EOF|(?m:^EOF$)|stream error"
                        r"|context deadline exceeded|\bhttp2: ")
RETRYABLE = frozenset({"network", "gateway"})
#: A Windows NTSTATUS failure code as a process exit code (0xC0000000 and up): WINDOWS ended the
#: process. gh's own exit codes are 0, 1, 2, 4 and 8.
NT_FAILURE = 0xC0000000
#: (what happened, Windows's own name). SHORT on purpose: the line is read through words(), which
#: cuts at 160, and the exit code and the attempt count sit at its END (review 810: a 191-character
#: name lost both). No cause is given: why Windows could not start it is not measured.
NT_NAMES = {
    0xC0000142: ("gh.exe could not start", "STATUS_DLL_INIT_FAILED"),
    0xC000013A: ("gh.exe was interrupted", "STATUS_CONTROL_C_EXIT"),
}
#: of those, the codes that mean the process never ran a line: the call reached nobody, so a READ
#: is asked again. Only what has been SEEN here is listed.
NT_UNSTARTED = frozenset({0xC0000142})
#: what read() writes where gh's words would be; classify() reads it back as `local`
_LOCAL = "this machine: "


def windows_ended(res: tuple) -> int:
    """The NTSTATUS code when Windows, not gh, ended the call AND it printed nothing; else 0.
    With words (gh got far enough to say something) the words decide, as for any other failure."""
    rc = res[0]
    return rc if isinstance(rc, int) and rc >= NT_FAILURE and not str(res[-1] or "").strip() else 0


def _nt_words(code: int) -> str:
    what, status = NT_NAMES.get(code, ("Windows ended gh.exe", ""))
    return f"{_LOCAL}{what} (exit 0x{code:08X}{' ' + status if status else ''})"


def classify(err: str) -> str:
    """What kind of failure gh's words describe: network | gateway | auth | rate | local | other.

    ORDER IS THE RULE. No answer at all (url.Error, DNS) is the network whatever else the text
    says. An HTTP status is an ANSWER, read before any word match: a 404 whose message happens to
    contain "EOF" is not a blink. 502/503/504 is GitHub's edge giving up on a read (gateway,
    retried); 401 is auth; a 403/429 that says "rate limit" is that; any other status is `other`
    and is returned once with gh's own words, as before."""
    err = str(err or "")
    if err.startswith(_LOCAL):
        return "local"  # read()'s own words for a gh.exe Windows ended: not GitHub, not the network
    if _NO_ANSWER.search(err):
        return "network"
    m = _HTTP.search(err)
    if m:
        code = m.group(1)
        if code in ("502", "503", "504"):
            return "gateway"
        if code == "401":
            return "auth"
        return "rate" if code in ("403", "429") and _RATE.search(err) else "other"
    if _AUTH.search(err):
        return "auth"
    if _RATE.search(err):
        return "rate"
    if _TIMEOUT.search(err) or _NET_WORDS.search(err):
        return "network"
    return "other"


def words(err: str, limit: int = 160) -> str:
    """gh's own first line, on one line: what a status file and a brief row can carry. A URL longer
    than 48 characters is cut to its host: in `Get "<200 chars>": EOF` the cause is the LAST word."""
    for line in str(err or "").splitlines():
        if line.strip():
            line = _URL.sub(lambda m: m.group(0) if len(m.group(0)) <= 48 else f'"{m.group(1)}/..."', line)
            return " ".join(line.split())[:limit]
    return "no error text"


def why(err: str) -> str:
    """The could-not-look reason, naming the CAUSE first so the reader goes to the right fix."""
    w = words(err)
    return {"network": f"network: GitHub unreachable ({w})",
            "gateway": f"GitHub gateway error ({w})",
            "local": w,  # already "this machine: ..."
            "auth": f"auth: gh's credential is missing or was refused ({w})",
            "rate": f"rate limit: GitHub refused the call ({w})"}.get(classify(err), f"gh failed ({w})")


def reset(budget_s: float | None = None) -> None:
    """Start a run: forget what earlier calls learned and start the clock. `budget_s` is how long
    this run may keep asking GitHub (late() below); None = no budget, the caller bounds itself."""
    _STATE.update(dry=0, t0=CLOCK(), budget=budget_s, kills=0)
    _STATE.pop("start", None)
    STATS.update(retries=0, exhausted=0, not_asked=0)
    TIMING.update(slowest_s=0.0, longest_timeout_s=0, grown=0)


def call_timeout(floor_s: float) -> int:
    """The timeout, in whole seconds, for the gh call about to be made (A CALL'S TIMEOUT IS PRICED).
    A runner asks this per call; inside read() it knows how many of the read's attempts we killed."""
    t = max(floor_s, PRICE_X * TIMING["slowest_s"]) * TIMEOUT_GROWTH ** _STATE["kills"]
    t = min(t, max(TIMEOUT_CEIL_S, floor_s))
    budget, t0 = _STATE["budget"], _STATE["t0"]
    if budget is not None and t0 is not None:
        t = min(t, max(floor_s, budget - (CLOCK() - t0)))  # a call begun in the budget ends by budget + floor
    t = int(-(-t // 1))  # whole seconds, rounded up: subprocess prints "timed out after 30 seconds"
    TIMING["longest_timeout_s"] = max(TIMING["longest_timeout_s"], t)
    TIMING["grown"] += t > floor_s
    return t


def _own_kill(res: tuple) -> bool:
    """Our own timeout ended this call (never gh's or Go's, which carry a url.Error)."""
    err = str(res[-1] or "")
    return res[0] != 0 and bool(_TIMEOUT.search(err)) and not _NO_ANSWER.search(err)


def start_cost(call: Callable[[list[str]], tuple]) -> float | None:
    """Seconds `call(["--version"])` took -- gh starting, no network -- or None when it failed."""
    t0 = CLOCK()
    res = call(["--version"])
    return CLOCK() - t0 if res[0] == 0 else None


def late(who: str = "GitHub") -> str:
    """"" while the run is inside its budget, else why the next read is NOT asked, in words
    (`who` = the far end a ride() caller is asking, when that is not GitHub).

    A read wrapper returns this as its failure instead of calling gh, so a run in an outage ends
    with its status written and each unreached row saying so, never killed at the task's limit."""
    spent = _over()
    if spent is None:
        return ""
    STATS["not_asked"] += 1
    return f"not asked: this run had spent {spent:.0f}s of the {_STATE['budget']:.0f}s it may spend asking {who}"


def _over(ahead: float = 0.0) -> float | None:
    """Seconds this run has spent, when that (plus `ahead`, a wait about to be slept) is past its
    budget; else None. Counts nothing."""
    budget, t0 = _STATE["budget"], _STATE["t0"]
    if budget is None or t0 is None:
        return None
    spent = CLOCK() - t0
    return spent if spent + ahead > budget else None


def stats() -> dict:
    """STATS for a status file. Says so when the retry itself is missing: without tenacity ride()
    makes one attempt and raises as before, and three zeroes would read as "nothing blinked"."""
    return {**STATS, **({"unavailable": MISSING_DEP} if tenacity is None else {})}


def _blinked(res: tuple) -> bool:
    return res[0] != 0 and (classify(str(res[-1])) in RETRYABLE or windows_ended(res) in NT_UNSTARTED)


def _spent(err: str, attempts: int, note: str) -> str:
    """The exhausted read in words: never the command line (a consumer's parity lint quoted a token-bearing argv)."""
    if _TIMEOUT.search(err) and not _NO_ANSWER.search(err):
        m = re.search(r"timed out after (\d+)", err)  # absent when only the type name survived
        return f"gh timed out{f' ({m.group(1)}s)' if m else ''} on {attempts} attempt(s){note}"
    return f"{words(err, 100)} on {attempts} attempt(s){note}"


def _attempt(fn: Callable[[], object], blink: Callable[[BaseException], bool], waits: tuple[float, ...],
             sleep: Callable[[float], None] | None,
             answered: Callable[[object], bool] = lambda val: True) -> tuple[object, Exception | None, int, str]:
    """The ONE retry loop: `fn()` until it stops RAISING a blink or `waits` is spent.
    -> (value, None, attempts, "") or (None, the last exception, attempts, why it was not retried).
    Counts STATS and the run's dry streak; read() and ride() are its two faces."""
    dry = _STATE["dry"] >= DRY_LIMIT
    plan = () if (dry or tenacity is None) else tuple(waits)
    note = (f" (not retried: {DRY_LIMIT} reads in a row had already spent every retry)" if dry
            else f" (not retried: {MISSING_DEP})" if tenacity is None else "")
    made = 0

    def once() -> object:
        nonlocal made
        made += 1
        return fn()

    try:
        if plan:
            val = tenacity.Retrying(
                retry=tenacity.retry_if_exception(blink),
                # ...and a retry is never STARTED past the run's budget: a 60 s read begun at 419 s
                # would otherwise cost 60 + 5 + 60 more (reviewer, 2026-11-25). The wait that would
                # be slept first counts: the retry starts AFTER it.
                stop=tenacity.stop_any(tenacity.stop_after_attempt(len(plan) + 1),
                                       lambda rs: _over(plan[min(rs.attempt_number, len(plan)) - 1]) is not None),
                wait=tenacity.wait_chain(*(tenacity.wait_fixed(w) for w in plan)),
                sleep=sleep or SLEEP, reraise=True)(once)
        else:
            val = once()
    except Exception as exc:  # noqa: BLE001 -- handed back to the caller, which re-raises or words it
        STATS["retries"] += made - 1
        if blink(exc):
            _STATE["dry"] += 1
            STATS["exhausted"] += 1
        else:
            _STATE["dry"] = 0  # an ANSWER, even a refusal: the far end is reachable
        return None, exc, made, note
    STATS["retries"] += made - 1
    if answered(val):  # a value nobody at the far end produced (a gh.exe crash) leaves a dry run dry
        _STATE["dry"] = 0
    return val, None, made, ""


class _Blinked(Exception):
    """A gh result that blinked, carried through _attempt (whose retry is on what is RAISED)."""

    def __init__(self, res: tuple) -> None:
        super().__init__("gh blinked")
        self.res = res


def read(call: Callable[[list[str]], tuple], argv: list[str], waits: tuple[float, ...] = READ_WAITS,
         sleep: Callable[[float], None] | None = None,
         start: Callable[[], float | None] | None = None) -> tuple:
    """`call(argv)` for a READ, retried while it blinks; the result in the caller's own shape.

    Each attempt is timed: one GitHub ANSWERED prices the run's later timeouts (call_timeout), one
    WE killed backs off the next attempt's. `start` (start_cost over the caller's runner) is asked
    only when the read died on our own kill every time: a slow or failed start is named the machine."""
    def once() -> tuple:
        t0 = CLOCK()
        res = call(argv)
        if _own_kill(res):
            _STATE["kills"] += 1
        elif not _blinked(res) and not windows_ended(res):
            TIMING["slowest_s"] = max(TIMING["slowest_s"], round(CLOCK() - t0, 2))
        if _blinked(res):
            raise _Blinked(res)
        return res

    # a result Windows ended is not an ANSWER: _attempt does not let it re-arm a run that went dry
    _STATE["kills"] = 0
    try:
        val, exc, made, note = _attempt(once, lambda e: isinstance(e, _Blinked), waits, sleep,
                                        answered=lambda v: not windows_ended(v))
    finally:
        _STATE["kills"] = 0
    if exc is not None and isinstance(exc, _Blinked) and start is not None and _own_kill(exc.res):
        if "start" not in _STATE:  # once a run: in an outage every read dies this way, and each check costs a gh start
            _STATE["start"] = start()
        took = _STATE["start"]
        if took is None or took > START_SLOW_S:
            said = "could not print its version" if took is None else f"took {took:.0f}s to print its version"
            return (*exc.res[:-1], f"{_LOCAL}gh {said} (normally <1 s), not GitHub -- "
                                   f"{_spent(str(exc.res[-1]), made, note)}")
    if exc is None:
        code = windows_ended(val)  # ended by Windows and NOT retried (an interrupt, a crash): named
        return (*val[:-1], _nt_words(code)) if code else val  # else GitHub answered (even a 404)
    if not isinstance(exc, _Blinked):
        raise exc  # the caller's own runner raised: its bug, not a blink
    code = windows_ended(exc.res)
    if code:
        return (*exc.res[:-1], f"{_nt_words(code)} on {made} attempt(s){note}")
    return (*exc.res[:-1], _spent(str(exc.res[-1]), made, note))


#: a gateway giving up on a read: HTTP's three, and Cloudflare's "the origin did not answer" (the
#: services behind such a tunnel)
GATEWAY_CODES = frozenset({502, 503, 504, 520, 521, 522, 523, 524})
#: of those, the ones that say the gateway never REACHED the origin (Cloudflare 521 "web server is
#: down", 522 "connection timed out", 523 "origin is unreachable"): the request was not delivered.
#: Every other gateway status may follow a delivered request: 504 / 524 are the gateway giving up
#: WAITING, 520 is an answer it could not read, 502 / 503 do not say which.
UNSENT_CODES = frozenset({521, 522, 523})


def url_blink(exc: BaseException) -> bool:
    """Is this urllib failure a blink? No answer at all -- a URLError that is not an HTTP status (DNS,
    refused, TLS, a connect timeout), a timeout, a dropped connection or a TLS error while the
    reply was being read -- or a gateway status.
    Every other HTTP status is an ANSWER (a 401 is a verdict on the credential, asked once)."""
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code in GATEWAY_CODES
    return isinstance(exc, (urllib.error.URLError, TimeoutError, ConnectionError, ssl.SSLError))


def sent_blink(exc: BaseException) -> bool:
    """The blink test for a call that RUNS something on the far end (`POST /ops/exec`): asked again
    ONLY when the request provably did not arrive, because asking again runs the command twice.

    urllib tells the two halves apart by TYPE: an error while connecting or sending (DNS, refused,
    TLS, a connect timeout) is wrapped in URLError; one raised while reading the reply -- a bare
    TimeoutError, ConnectionResetError or RemoteDisconnected -- comes after the whole request went
    out, and is never retried (measured by the reviewer against a server that reads the POST and
    then drops the connection: the first cut of this re-sent it). Of the HTTP statuses, only
    UNSENT_CODES."""
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code in UNSENT_CODES
    return isinstance(exc, urllib.error.URLError)


def scripted_door(*script: object) -> tuple[Callable[..., object], list[int]]:
    """SELFTEST ONLY: a stand-in for `urllib.request.urlopen` that plays `script` in order (the last
    step repeats): an exception is raised, anything else is called for its reply.
    -> (door, [times asked]). One copy, shared by the detectors that stub the same door."""
    steps, asked = list(script), [0]

    def door(_req: object, timeout: float = 0) -> object:  # noqa: ARG001
        asked[0] += 1
        step = steps.pop(0) if len(steps) > 1 else steps[0]
        if isinstance(step, BaseException):
            raise step
        return step()

    return door, asked


def ride(fn: Callable[[], object], blink: Callable[[BaseException], bool] = url_blink,
         waits: tuple[float, ...] = READ_WAITS, sleep: Callable[[float], None] | None = None) -> object:
    """`fn()` for a READ over any transport, retried while it raises a blink; then its value, or the
    last exception re-raised unchanged so the caller's own handlers and wording still apply."""
    val, exc, _made, _note = _attempt(fn, blink, waits, sleep)
    if exc is not None:
        raise exc
    return val


def whoami(call: Callable[[list[str]], tuple], waits: tuple[float, ...] = PROBE_WAITS,
           sleep: Callable[[float], None] | None = None,
           start: Callable[[], float | None] | None = None) -> tuple[str | None, str]:
    """The run's first call: who gh is logged in as -> (login, "") or (None, why it could not say)."""
    if tenacity is None:
        return None, f"setup: {MISSING_DEP}"
    res = read(call, ["api", "user", "--jq", ".login"], waits, sleep, start)
    if res[0] != 0:
        return None, why(str(res[-1]))
    login = str(res[1]).strip()
    return (login, "") if login else (None, "gh failed (`gh api user` answered with no login)")


# ---- selftest ---------------------------------------------------------------------------------
#: gh's own output. CAPTURED on this workstation, gh 2.105.0, 2026-11-25: tls (the 18:35Z status
#: file), kill (the 17:35Z brief), 502 (the 11-13 brief), refused / dns (HTTPS_PROXY at a closed port /
#: an unresolvable proxy), 401 (a bad GH_TOKEN), nologin / nohosts (an empty GH_CONFIG_DIR), 404.
#: CONSTRUCTED from Go's and GitHub's documented wording, not seen here: reset, rate, 403, 404eof, missing,
#: h2. PREFIXES from the reviewer's read of gh 2.105.0 (`gh run list` / `gh workflow list` / `gh run
#: view --log` over a cut network), their causes constructed: runs, workflows, job.
LIVE = {
    "tls": 'Get "https://api.github.com/user": net/http: TLS handshake timeout',
    "refused": ('Post "https://api.github.com/graphql": proxyconnect tcp: dial tcp 127.0.0.1:9: connectex: No '
                "connection could be made because the target machine actively refused it."),
    "dns": "error connecting to nonexistent.invalid\ncheck your internet connection or https://githubstatus.com",
    "reset": "read tcp 198.51.100.7:51234->203.0.113.6:443: wsarecv: An existing connection was forcibly closed by the remote host.",
    "kill": "TimeoutExpired: Command '['gh', 'api', 'user', '--jq', '.login']' timed out after 15 seconds",
    "kill_bare": "Command '['gh', 'auth', 'status']' timed out after 15 seconds",
    "kill_type": "TimeoutExpired",
    "502": "gh: Server Error (HTTP 502)",
    "401": "gh: Bad credentials (HTTP 401)",
    "nologin": ("To get started with GitHub CLI, please run:  gh auth login\nAlternatively, populate the GH_TOKEN "
                "environment variable with a GitHub API authentication token."),
    "nohosts": "You are not logged into any GitHub hosts. To log in, run: gh auth login",
    "404": "gh: Not Found (HTTP 404)",
    "rate": "gh: API rate limit exceeded for user ID 1. (HTTP 403)",
    "403": "gh: Resource not accessible by personal access token (HTTP 403)",
    "404eof": "gh: unexpected EOF in the path you asked for (HTTP 404)",
    "missing": "FileNotFoundError: [WinError 2] The system cannot find the file specified",
    "h2": "http2: client connection lost",
    "runs": ('failed to get runs: Get "https://api.github.com/repos/o/r/actions/workflows/ci.yml/runs?branch=main'
             '&per_page=20&exclude_pull_requests=true": EOF'),
    "workflows": 'could not get workflows: Get "https://api.github.com/repos/o/r/actions/workflows?per_page=100": EOF',
    "job": 'failed to get job: Get "https://api.github.com/repos/o/r/actions/jobs/1": http2: client connection lost',
}
WANT = {"tls": "network", "refused": "network", "dns": "network", "reset": "network", "kill": "network",
        "kill_bare": "network", "kill_type": "network", "502": "gateway", "401": "auth", "nologin": "auth",
        "nohosts": "auth", "404": "other", "rate": "rate", "403": "other", "404eof": "other", "missing": "other",
        "h2": "network", "runs": "network", "workflows": "network", "job": "network"}


def _priced_selftest(check: Callable[[str, bool], None], seq: Callable, ok3: tuple) -> None:
    """A CALL'S TIMEOUT IS PRICED: priced, backed off, bounded, and the machine named apart from GitHub."""
    global CLOCK
    held_clock, t = CLOCK, [1000.0]
    CLOCK = lambda: t[0]  # noqa: E731
    kill = LIVE["kill"]
    try:
        reset()
        check(f"an idle run gives the floor, nothing grown: {call_timeout(15)} {TIMING}",
              call_timeout(15) == 15 and TIMING["grown"] == 0 and TIMING["longest_timeout_s"] == 15)

        def answering(cost: float, res: tuple = ok3):
            def call(argv: list[str]) -> tuple:
                t[0] += cost
                return res
            return call
        read(answering(10.0), ["x"])
        priced = call_timeout(15)
        check(f"a 10 s answer prices the next call at 3x: {priced} {TIMING}",
              TIMING["slowest_s"] == 10.0 and priced == 30 and TIMING["grown"] == 1 and TIMING["longest_timeout_s"] == 30)
        read(answering(40.0, (1, "", LIVE["404"])), ["x"])  # a 404 is an ANSWER: its cost counts
        check(f"a 40 s answer (even a 404) prices up to the ceiling, never past it: {call_timeout(15)}",
              TIMING["slowest_s"] == 40.0 and call_timeout(15) == TIMEOUT_CEIL_S)
        reset()
        TIMING["slowest_s"] = 10.3
        priced = call_timeout(15)
        check(f"a timeout is whole seconds, rounded UP (30.9 -> 31): {priced!r}", priced == 31 and type(priced) is int)
        reset()
        read(answering(30.0, (0xC000013A, "", "")), ["x"])  # Windows interrupted gh: nobody answered
        check(f"a call Windows ended prices nothing: {TIMING}", TIMING["slowest_s"] == 0.0)
        reset()
        check("_own_kill: our kill is ours; a url.Error that says 'timed out after' is the network's",
              _own_kill((127, "", kill)) and not _own_kill((1, "", 'Get "https://api.github.com/x": '
                                                             'read timed out after 10 seconds')))
        check("a caller's floor over the ceiling is kept", call_timeout(120) == 120)
        read(answering(30.0, (1, "", LIVE["tls"])), ["x"], sleep=lambda s: None)
        check(f"a blink's cost prices nothing (no answer came): {TIMING}", TIMING["slowest_s"] == 0.0)
        # BACKED OFF: each attempt after our own kill gets twice the last; the kills are not answers
        reset()
        given: list = []
        script = iter(((127, "", kill), (127, "", kill), ok3))

        def starved(argv: list[str]) -> tuple:
            given.append(call_timeout(15))
            res = next(script)
            t[0] += given[-1] if res[0] else 1.0
            return res
        got = read(starved, ["x"], waits=PROBE_WAITS, sleep=lambda s: None)
        check(f"killed twice -> 15, 30, 60, then answered; the kills price nothing: {given} {got} {TIMING}",
              given == [15, 30, 60] and got == ok3 and TIMING["slowest_s"] == 1.0 and _STATE["kills"] == 0
              and call_timeout(15) == 15)
        # BOUNDED by the run's budget: never past what is left of it, floor kept
        reset(budget_s=100.0)
        TIMING["slowest_s"] = 20.0
        t[0] += 60.0
        check(f"40 s left, priced 60 -> 40: {call_timeout(15)}", call_timeout(15) == 40)
        t[0] += 35.0
        check(f"5 s left -> the floor, so a call begun in the budget ends by budget + floor: {call_timeout(15)}",
              call_timeout(15) == 15)
        # WHICH ONE WAS IT: a read that died on our own kills asks how long gh takes to start
        for took, want in ((40.0, "this machine: gh took 40s to print its version (normally <1 s), not GitHub -- "
                                  "gh timed out (15s) on 2 attempt(s)"),
                           (None, "this machine: gh could not print its version (normally <1 s), not GitHub -- "
                                  "gh timed out (15s) on 2 attempt(s)"),
                           (0.1, "gh timed out (15s) on 2 attempt(s)")):
            reset()
            asked: list = []
            got = read(seq((127, "", kill))[0], ["x"], sleep=lambda s: None,
                       start=lambda took=took: (asked.append(1), took)[1])
            check(f"killed every time, gh starts in {took} -> {got[2]!r}",
                  got[2] == want and classify(got[2]) == ("network" if took == 0.1 else "local") and asked == [1])
        reset()
        asked = []
        call = seq((127, "", kill))[0]
        for _ in range(3):
            got = read(call, ["x"], sleep=lambda s: None, start=lambda: (asked.append(1), 40.0)[1])
        check(f"the start is checked ONCE a run (an outage kills every read): {asked} {got[2]!r}",
              asked == [1] and got[2].startswith("this machine: gh took 40s"))
        reset()
        asked = []
        read(seq((1, "", LIVE["tls"]))[0], ["x"], sleep=lambda s: None, start=lambda: (asked.append(1), 40.0)[1])
        read(seq(ok3)[0], ["x"], start=lambda: (asked.append(1), 40.0)[1])
        check("no start check for a blink gh named, or an answer", not asked)
        reset()
        me, reason = whoami(seq((127, "", kill))[0], sleep=lambda s: None, start=lambda: 40.0)
        check(f"the probe on a starved machine names the machine, its attempt count kept: {reason}",
              me is None and reason.startswith("this machine: gh took 40s") and reason.endswith("on 4 attempt(s)")
              and len(reason) <= 160)
        # THE ARITHMETIC (module docstring): GitHub hanging AT the probe, every attempt killed at its
        # priced timeout, every wait slept, then the start check at the floor -- inside the budget
        reset(budget_s=RUN_BUDGET_S)

        def hung(argv: list[str]) -> tuple:
            t[0] += call_timeout(15)
            return 127, "", kill

        def nap(s: float) -> None:
            t[0] += s
        t0 = t[0]
        whoami(hung, sleep=nap, start=lambda: start_cost(hung))
        check(f"a probe into a hang costs 15+5+30+15+60+30+90 + a 15 s start check = 260 s: {t[0] - t0:.0f}",
              t[0] - t0 == 260 and t[0] - t0 < RUN_BUDGET_S)
    finally:
        CLOCK = held_clock


def selftest() -> int:
    global tenacity
    fails: list[str] = []

    def check(name: str, ok: bool) -> None:
        if not ok:
            fails.append(name)

    check("tenacity is importable (the caller's lock): without it nothing here retries", tenacity is not None)
    for key, want in WANT.items():
        check(f"classify {key}: {classify(LIVE[key])} != {want}", classify(LIVE[key]) == want)
    check("why() says network for a transport failure, in gh's words",
          why(LIVE["tls"]).startswith("network: ") and "TLS handshake timeout" in why(LIVE["tls"]))
    check("why() says auth for a 401 and for no login, never network",
          all(why(LIVE[k]).startswith("auth: ") for k in ("401", "nologin", "nohosts")))
    check("why() keeps a 404 as gh's own answer", why(LIVE["404"]) == "gh failed (gh: Not Found (HTTP 404))")
    check("why() names a rate limit apart from auth", why(LIVE["rate"]).startswith("rate limit: "))
    check("words() is one line", "\n" not in words(LIVE["dns"]) and words("") == "no error text")

    def seq(*answers: tuple):
        calls: list = []
        it = iter(answers)

        def call(argv: list[str]) -> tuple:
            calls.append(argv)
            return next(it, answers[-1])
        return call, calls

    ok3, ok2 = (0, "me\n", ""), (0, "me\n")
    # a blink, then an answer: retried, one wait, counted
    for key in ("tls", "refused", "dns", "reset", "kill", "502", "h2", "runs", "workflows", "job"):
        reset()
        slept: list = []
        call, calls = seq((1, "", LIVE[key]), ok3)
        got = read(call, ["api", "x"], sleep=slept.append)
        check(f"{key} then success -> recovered after one wait: {got} {slept}",
              got == ok3 and len(calls) == 2 and slept == [READ_WAITS[0]] and STATS["retries"] == 1
              and not _STATE["dry"])
    # an ANSWER is returned once, untouched, in both tuple shapes
    for key in ("401", "nologin", "404", "rate", "403", "404eof", "missing"):
        reset()
        slept = []
        call, calls = seq((1, "", LIVE[key]))
        got = read(call, ["api", "x"], sleep=slept.append)
        check(f"{key} is not retried, gh's words kept: {got}", got == (1, "", LIVE[key]) and len(calls) == 1 and not slept)
        call, calls = seq((1, LIVE[key]))
        check(f"{key} (rc, out) shape is not retried", read(call, ["x"], sleep=slept.append) == (1, LIVE[key]) and not slept)
    # A gh.exe WINDOWS COULD NOT START (2026-11-25 20:50Z, rc 3221225794 and no output): this
    # machine's blink. Retried, and named -- never a bare number, never "network" or "auth".
    unstarted = 0xC0000142
    for shape, good in (((unstarted, "", ""), ok3), ((unstarted, ""), ok2)):
        reset()
        slept = []
        call, calls = seq(shape, good)
        got = read(call, ["api", "graphql"], sleep=slept.append)
        check(f"gh.exe did not start, then did -> recovered after one wait: {got} {slept}",
              got == good and len(calls) == 2 and slept == [READ_WAITS[0]] and STATS["retries"] == 1)
    reset()
    slept = []
    call, calls = seq((unstarted, "", ""))
    got = read(call, ["api", "graphql"], sleep=slept.append)
    check(f"gh.exe never starting is bounded and NAMED: {got}",
          got[:2] == (unstarted, "") and len(calls) == 2 and classify(got[2]) == "local" and STATS["exhausted"] == 1
          and got[2] == "this machine: gh.exe could not start (exit 0xC0000142 STATUS_DLL_INIT_FAILED) on 2 attempt(s)"
          and why(got[2]) == got[2])   # what a status file carries is the WHOLE line, code and count kept
    reset()
    call, calls = seq((unstarted, "", ""))
    who = whoami(call, sleep=lambda s: None)
    check(f"the probe over a gh.exe that never starts: this machine, not auth, not network: {who}",
          who[0] is None and who[1].startswith("this machine: ") and len(calls) == len(PROBE_WAITS) + 1
          and who[1].endswith(f"(exit 0xC0000142 STATUS_DLL_INIT_FAILED) on {len(PROBE_WAITS) + 1} attempt(s)"))
    for code, word in ((0xC000013A, "interrupted"), (0xC0000005, "Windows ended gh.exe")):
        reset()
        slept = []
        call, calls = seq((code, "", ""))
        got = read(call, ["api", "x"], sleep=slept.append)
        check(f"0x{code:08X} is named and NOT retried (only a process that never ran is asked again): {got}",
              len(calls) == 1 and not slept and got[:2] == (code, "") and word in got[2]
              and f"0x{code:08X}" in got[2] and "attempt" not in got[2] and classify(got[2]) == "local")
    # ...and only an NTSTATUS code WITH NO WORDS is Windows's: words decide, a plain failure is gh's
    for res in ((unstarted, "", LIVE["404"]), (1, "", ""), (1, ""), (-9, "", ""), (0xBFFFFFFF, "", "")):
        reset()
        slept = []
        call, calls = seq(res)
        check(f"{res} is not a gh.exe Windows ended: returned once, untouched",
              read(call, ["api", "x"], sleep=slept.append) == res and len(calls) == 1 and not slept)
    # THE EDGES of that rule, each one a mutant that survived the first run (mut810): where the
    # words go a runner may put None or bare whitespace, and the (rc, out) shape has no third slot
    for res in ((unstarted, "", None), (unstarted, "", "\n"), (unstarted, " \r\n")):
        reset()
        slept = []
        call, calls = seq(res)
        got = read(call, ["api", "x"], sleep=slept.append)
        check(f"{res!r}: no words at all is still a gh.exe that never ran -- retried, named, same shape: {got}",
              len(calls) == 2 and len(got) == len(res) and got[:-1] == res[:-1]
              and "could not start" in got[-1] and got[-1].endswith("on 2 attempt(s)"))
    reset()
    call, calls = seq((0xC000013A, ""))
    got = read(call, ["api", "x"], sleep=lambda s: None)
    check(f"an interrupt in the (rc, out) shape is named in place, still two slots: {got}",
          len(calls) == 1 and len(got) == 2 and got[0] == 0xC000013A and "interrupted" in got[1])
    reset()
    call, calls = seq((NT_FAILURE, "", ""))
    got = read(call, ["api", "x"], sleep=lambda s: None)
    check(f"the lowest NTSTATUS failure code is Windows's too: {got}",
          len(calls) == 1 and got[2] == "this machine: Windows ended gh.exe (exit 0xC0000000)")
    for res in ((None, "", ""), ("1", "", "")):
        reset()
        call, calls = seq(res)
        check(f"{res!r}: an rc that is not a number is not compared with one: returned once, untouched",
              read(call, ["api", "x"], sleep=lambda s: None) == res and len(calls) == 1)
    check("gh's own words are the network's even when they quote ours",
          classify("dial tcp 203.0.113.7:443: this machine: connectex refused") == "network")
    # ...and an unstarted gh.exe AFTER the run went dry gets one attempt and says why, like any blink
    reset()
    for _ in range(DRY_LIMIT):
        call, calls = seq((unstarted, "", ""))
        read(call, ["api", "x"], sleep=lambda s: None)
    call, calls = seq((unstarted, "", ""))
    got = read(call, ["api", "x"], sleep=lambda s: None)
    check(f"a gh.exe that never starts on a dry run: one attempt, named, and why it was not retried: {got}",
          len(calls) == 1 and got[2].startswith("this machine: ")
          and got[2].endswith(f"on 1 attempt(s) (not retried: {DRY_LIMIT} reads in a row had already spent every retry)"))
    # (with tenacity missing the note is longer and IS cut, mid pip path: code and count come first)
    check(f"...and that line still fits what a status file carries, whole ({len(got[2])} chars)",
          why(got[2]) == got[2])
    # ...a crash is not an ANSWER: it does not re-arm a run that went dry (review 810)
    call, calls = seq((0xC0000005, "", ""))
    read(call, ["api", "x"], sleep=lambda s: None)
    call, calls = seq((unstarted, "", ""))
    read(call, ["api", "x"], sleep=lambda s: None)
    check(f"a gh.exe crash on a dry run leaves it dry: the next read still gets one attempt ({len(calls)})",
          len(calls) == 1 and _STATE["dry"] >= DRY_LIMIT)
    call, calls = seq((1, "", LIVE["404"]), (unstarted, "", ""))
    read(call, ["api", "x"], sleep=lambda s: None)
    read(call, ["api", "x"], sleep=lambda s: None)
    check(f"...while a real answer (a 404) does re-arm it: the next unstarted read is retried ({len(calls)})",
          len(calls) == 3)
    # a blink on EVERY attempt: bounded, in words, the network marked down
    reset()
    slept = []
    call, calls = seq((1, "", LIVE["tls"]))
    got = read(call, ["api", "x"], waits=PROBE_WAITS, sleep=slept.append)
    check(f"a transport failure on every attempt is bounded and says so: {got} {slept}",
          got[0] == 1 and len(calls) == len(PROBE_WAITS) + 1 and slept == list(PROBE_WAITS)
          and got[2] == f"{LIVE['tls']} on {len(PROBE_WAITS) + 1} attempt(s)" and classify(got[2]) == "network"
          and STATS == {"retries": len(PROBE_WAITS), "exhausted": 1, "not_asked": 0} and _STATE["dry"] == 1)
    reset()
    call, calls = seq((127, "", LIVE["kill"]))
    got = read(call, ["api", "x"], sleep=lambda s: None)
    check(f"our own timeout is named in words, never the command line: {got}",
          got[2] == "gh timed out (15s) on 2 attempt(s)" and classify(got[2]) == "network")
    reset()
    call, calls = seq((1, LIVE["kill_type"]))
    got = read(call, ["x"], sleep=lambda s: None)
    check(f"a bare TimeoutExpired (held_pr_gates._gh) is a timeout too: {got}", got == (1, "gh timed out on 2 attempt(s)"))
    reset()
    call, calls = seq((1, "", LIVE["502"]))
    got = read(call, ["api", "x"], sleep=lambda s: None)
    check(f"a gateway error on every attempt keeps gh's words: {got}",
          got[2] == "gh: Server Error (HTTP 502) on 2 attempt(s)" and classify(got[2]) == "gateway")
    # a long URL does not eat the cause: the exhausted read still says EOF, and names no query string
    reset()
    call, calls = seq((1, LIVE["runs"]))
    got = read(call, ["run", "list"], sleep=lambda s: None)
    check(f"a prefixed transport error keeps its CAUSE past a long URL: {got}",
          got == (1, 'failed to get runs: Get "https://api.github.com/...": EOF on 2 attempt(s)')
          and classify(got[1]) == "network")
    # THE RUN IS BOUNDED (1): DRY_LIMIT reads in a row with no answer, then one attempt each
    reset()
    slept = []
    call, calls = seq((1, "", LIVE["tls"]))
    for i in range(DRY_LIMIT):
        got = read(call, [f"r{i}"], sleep=slept.append)
        check(f"read {i + 1} of an outage still has its retry: {got}", got[2].endswith("on 2 attempt(s)"))
    got = read(call, ["next"], sleep=slept.append)
    check(f"after {DRY_LIMIT} exhausted reads in a row the next gets ONE attempt and says why: {got} {len(calls)}",
          len(calls) == 2 * DRY_LIMIT + 1 and len(slept) == DRY_LIMIT
          and got[2].endswith(f"on 1 attempt(s) (not retried: {DRY_LIMIT} reads in a row had already spent every retry)")
          and "network was" not in got[2])
    call, calls = seq((1, "", LIVE["404"]), (1, "", LIVE["tls"]), ok3)
    read(call, ["c"], sleep=slept.append)
    got = read(call, ["d"], sleep=slept.append)
    check(f"an ANSWER (even a 404) re-arms the retry: {got} {slept}", got == ok3 and len(slept) == DRY_LIMIT + 1)
    # ONE exhausted read strips nothing from the next (reviewer F1: a 502 twice, or one slow query
    # killed twice, then a read that blinks once -- it must still be retried to its answer)
    for first in ("502", "kill"):
        reset()
        slept = []
        call, calls = seq((1, "", LIVE[first]), (1, "", LIVE[first]), (127, "", LIVE["kill"]), ok3)
        spent = read(call, ["slow"], sleep=slept.append)
        got = read(call, ["next"], sleep=slept.append)
        check(f"{first} x2, then a timeout then success, recovers: {spent} {got}",
              spent[0] != 0 and "on 2 attempt(s)" in spent[2] and "not retried" not in spent[2]
              and got == ok3 and len(calls) == 4 and len(slept) == 2)
    # THE RUN IS BOUNDED (2): the budget. Inside it late() is silent; past it, the reason in words
    held_clock = CLOCK
    try:
        t = [1000.0]
        globals()["CLOCK"] = lambda: t[0]
        reset()
        t[0] += 10 ** 6
        check("no budget -> never late", late() == "" and STATS["not_asked"] == 0)
        reset(budget_s=RUN_BUDGET_S)
        t[0] += RUN_BUDGET_S
        check("at the budget -> not late yet", late() == "")
        t[0] += 11
        check(f"past the budget -> late, in words, counted, and not a blink: {late()}",
              late() == f"not asked: this run had spent 431s of the {RUN_BUDGET_S:.0f}s it may spend asking GitHub"
              and STATS["not_asked"] == 2 and classify(late()) == "other")
        reset(budget_s=RUN_BUDGET_S)
        check("reset() restarts the clock", late() == "" and STATS["not_asked"] == 0)
        # a read that blinks INSIDE the budget and comes back past it is not asked a second time
        reset(budget_s=RUN_BUDGET_S)
        slept = []

        def slow_blink(argv: list[str]) -> tuple:
            t[0] += RUN_BUDGET_S + 1  # one 60 s-class call that carried the run over its budget
            return 1, "", LIVE["tls"]
        got = read(slow_blink, ["x"], sleep=slept.append)
        check(f"a retry is not STARTED past the budget: {got} {slept}",
              got[0] == 1 and not slept and got[2].endswith("on 1 attempt(s)") and STATS["retries"] == 0)
        # ...and the wait before the retry is part of "started": 3 s short of the budget with a 5 s
        # wait ahead is not retried; 6 s short is
        for short, want_naps in ((READ_WAITS[0] - 2, []), (READ_WAITS[0] + 1, [READ_WAITS[0]])):
            reset(budget_s=RUN_BUDGET_S)
            slept = []
            answers = iter(((1, "", LIVE["tls"]), ok3))

            def near(argv: list[str], short: float = short, answers=answers) -> tuple:
                t[0] += RUN_BUDGET_S - short if t[0] == _STATE["t0"] else 0  # the FIRST attempt is the slow one
                return next(answers)
            got = read(near, ["x"], sleep=slept.append)
            check(f"{short:.0f}s short of the budget, a {READ_WAITS[0]:.0f}s wait ahead -> naps {want_naps}: {got} {slept}",
                  slept == want_naps and (got == ok3) == bool(want_naps))
        # ...and in a plan of SEVERAL waits (the run's first call) the wait weighed is the one about
        # to be slept, at every attempt. Each row: what one dead attempt costs under a 100 s budget
        # -> the waits slept. 43 s: after two attempts 91 s are gone, 15 more is past the budget
        # (5 would not be). 88 s: after one, 5 more fits (15 or 30 would not).
        waits3 = (5.0, 15.0, 30.0)
        for cost, want_naps in ((10.0, list(waits3)), (43.0, [5.0]), (88.0, [5.0])):
            reset(budget_s=100.0)
            slept = []

            def dead(argv: list[str], cost: float = cost) -> tuple:
                t[0] += cost
                return 1, "", LIVE["tls"]

            def nap(s: float) -> None:  # a wait costs the run its seconds, as a real one does
                slept.append(s)
                t[0] += s
            got = read(dead, ["x"], waits=waits3, sleep=nap)
            check(f"three waits planned, {cost:.0f}s an attempt, 100s budget -> naps {want_naps}: {got} {slept}",
                  slept == want_naps and got[2].endswith(f"on {len(want_naps) + 1} attempt(s)"))
    finally:
        globals()["CLOCK"] = held_clock
    check("the budget leaves room under a 10 min task limit: one call in flight at the slowest timeout here "
          "(60 s), then the status write", RUN_BUDGET_S + 60 + 60 <= 600)
    # ride(): the same loop for a READ that raises (urllib) -- a blink is ridden, an answer is not
    def http(code: int) -> urllib.error.HTTPError:
        return urllib.error.HTTPError("https://x.invalid/", code, "x", None, None)  # type: ignore[arg-type]

    def raising(*outcomes):
        calls: list = []

        def fn():
            calls.append(1)
            o = outcomes[min(len(calls), len(outcomes)) - 1]
            if isinstance(o, BaseException):
                raise o
            return o
        return fn, calls

    blinks = (urllib.error.URLError(TimeoutError("timed out")), urllib.error.URLError("getaddrinfo failed"),
              TimeoutError("The read operation timed out"), ConnectionResetError(10054, "reset"), http(502), http(522),
              ssl.SSLEOFError(8, "EOF occurred in violation of protocol"))
    for b in blinks:
        reset()
        slept = []
        fn, calls = raising(b, "ok")
        got = ride(fn, sleep=slept.append)
        check(f"ride: {type(b).__name__} {getattr(b, 'code', '')} then an answer -> ridden, one wait",
              got == "ok" and len(calls) == 2 and slept == [READ_WAITS[0]] and STATS["retries"] == 1 and url_blink(b))
    for a in (http(401), http(403), http(404), http(500), ValueError("bad json"), RuntimeError("exit_code 1")):
        reset()
        slept = []
        fn, calls = raising(a)
        try:
            ride(fn, sleep=slept.append)
            raised = None
        except Exception as e:  # noqa: BLE001
            raised = e
        check(f"ride: an ANSWER ({type(a).__name__} {getattr(a, 'code', '')}) is raised once, unchanged",
              raised is a and len(calls) == 1 and not slept and not url_blink(a) and STATS["exhausted"] == 0)
    reset()
    slept = []
    dead = urllib.error.URLError("no route")
    fn, calls = raising(dead)
    try:
        ride(fn, waits=PROBE_WAITS, sleep=slept.append)
        raised = None
    except urllib.error.URLError as e:
        raised = e
    check(f"ride: a blink on every attempt is bounded and re-raised as itself: {len(calls)} {slept}",
          raised is dead and len(calls) == len(PROBE_WAITS) + 1 and slept == list(PROBE_WAITS)
          and STATS == {"retries": len(PROBE_WAITS), "exhausted": 1, "not_asked": 0})
    # every gateway code is a blink for a READ, by name (a set that lost one must fail here)
    for code in (502, 503, 504, 520, 521, 522, 523, 524):
        check(f"url_blink: HTTP {code} is a gateway giving up on a read", url_blink(http(code)))
    check("url_blink: the gateway set is exactly those eight", len(GATEWAY_CODES) == 8)
    # sent_blink: only what provably did NOT arrive is asked again
    from http.client import IncompleteRead, RemoteDisconnected
    for name, exc, want in (
            ("a connect timeout (URLError)", urllib.error.URLError(TimeoutError("connect")), True),
            ("a refused / reset connect (URLError)", urllib.error.URLError(ConnectionResetError(10054, "reset")), True),
            ("DNS (URLError)", urllib.error.URLError("getaddrinfo failed"), True),
            ("a read timeout after the send", TimeoutError("read timed out"), False),
            ("a reset while reading the reply", ConnectionResetError(10054, "reset"), False),
            ("a dropped connection while reading the reply", RemoteDisconnected("closed"), False),
            ("a short body", IncompleteRead(b""), False),
            ("a TLS error while reading the reply", ssl.SSLEOFError(8, "EOF"), False),
            *((f"HTTP {c}", http(c), c in (521, 522, 523)) for c in (401, 404, 500, 502, 503, 504, 520, 521, 522, 523, 524))):
        check(f"sent_blink: {name} -> {'asked again' if want else 'NOT asked again'}", sent_blink(exc) is want)
    reset()
    fn, calls = raising(TimeoutError("ran long"), "ok")
    try:
        ride(fn, blink=sent_blink, sleep=lambda s: None)
        raised = None
    except TimeoutError as e:
        raised = e
    check("ride(blink=sent_blink): a command that ran long is raised once, never re-run", raised and len(calls) == 1)
    # ride(): an ANSWER that is raised (a 404) re-arms the retry after an outage, as read()'s does
    reset()
    slept = []
    for _ in range(DRY_LIMIT):
        try:
            ride(raising(dead)[0], sleep=slept.append)
        except urllib.error.URLError:
            pass
    check(f"ride: {DRY_LIMIT} dead reads in a row stop the retry", _STATE["dry"] == DRY_LIMIT and len(slept) == DRY_LIMIT)
    try:
        ride(raising(http(404))[0], sleep=slept.append)
    except urllib.error.HTTPError:
        pass
    fn, calls = raising(dead, "ok")
    check("ride: a raised ANSWER (404) re-arms the retry for the next read",
          ride(fn, sleep=slept.append) == "ok" and len(calls) == 2 and len(slept) == DRY_LIMIT + 1)
    check("stats() is STATS while the retry is available", stats() == STATS and "unavailable" not in stats())
    reset()
    boom = RuntimeError("the caller's own runner raised")
    try:
        read(lambda argv: (_ for _ in ()).throw(boom), ["x"], sleep=lambda s: None)
        raised = None
    except RuntimeError as e:
        raised = e
    check("read(): an exception from the caller's gh runner propagates as itself", raised is boom)
    # whoami: the first call of a run rides a blink of about a minute
    reset()
    slept = []
    call, calls = seq((1, "", LIVE["tls"]), (127, "", LIVE["kill"]), ok3)
    check("whoami rides two blinks and answers", whoami(call, sleep=slept.append) == ("me", "") and slept == [5.0, 15.0])
    check("the probe's waits cover a blink of about a minute, bounded", 45 <= sum(PROBE_WAITS) <= 90 and len(PROBE_WAITS) == 3)
    reset()
    call, calls = seq((1, LIVE["dns"]))
    me, reason = whoami(call, sleep=lambda s: None)
    check(f"whoami on a dead network -> None + network wording, bounded: {reason}",
          me is None and reason.startswith("network: GitHub unreachable (error connecting to")
          and "4 attempt(s)" in reason and len(calls) == 4)
    reset()
    call, calls = seq((1, "", LIVE["401"]))
    me, reason = whoami(call, sleep=lambda s: None)
    check(f"whoami on a 401 -> None + auth wording, ONE call: {reason}",
          me is None and reason == "auth: gh's credential is missing or was refused (gh: Bad credentials (HTTP 401))"
          and len(calls) == 1)
    reset()
    check("whoami with an empty login is not a pass", whoami(seq((0, "\n", ""))[0])[0] is None)
    check("whoami reads (rc, out) too", whoami(seq(ok2)[0]) == ("me", ""))
    _priced_selftest(check, seq, ok3)
    # without tenacity: whoami refuses in words, read makes one attempt and says the retry was missing
    held = tenacity
    tenacity = None
    try:
        reset()
        call, calls = seq(ok3)
        me, reason = whoami(call)
        check(f"no tenacity -> whoami is could-not-look naming the pip line, gh never asked: {reason}",
              me is None and reason == f"setup: {MISSING_DEP}" and not calls)
        call, calls = seq((1, "", LIVE["tls"]), ok3)
        got = read(call, ["x"], sleep=lambda s: None)
        check(f"no tenacity -> read is one attempt, saying so: {got}", len(calls) == 1 and MISSING_DEP in got[2])
        fn, calls = raising(dead, "ok")
        try:
            ride(fn, sleep=lambda s: None)
            raised = None
        except urllib.error.URLError as e:
            raised = e
        check("no tenacity -> ride is one attempt, and stats() says the retry is missing",
              raised is dead and len(calls) == 1 and stats().get("unavailable") == MISSING_DEP)
    finally:
        tenacity = held
        reset()

    for f in fails:
        print(f"FAIL {f}")
    print(f"gh_net selftest: {'FAIL' if fails else 'OK'} ({len(fails)} failed)")
    return 1 if fails else 0


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        sys.exit(selftest())
    print(__doc__)
    sys.exit(2)
