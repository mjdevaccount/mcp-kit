#!/usr/bin/env python3
"""transcript_tokens -- where a Claude Code workstation's tokens go, read from its transcripts.

A LIBRARY (plus `--selftest`). The caller owns every policy line -- targets, ledgers, plan moves,
status files -- and passes its paths by argument; this module owns the reading and the four pure
judgements below. Cost of a call ~= the context it re-reads, so the unit is the CONTEXT of each
call, and the numbers that matter are per session: PEAK context and SHARE of the window's weight.

WEIGHT, not dollars. Relative units = Opus-input-token equivalents:
  input x1 + cache_write x2 (the 1h TTL rate) + cache_read x0.1 + output x5, times a model
  multiplier (MODEL_X: opus 1, sonnet 0.6, haiku 0.2, fable 3 -- the fable figure is an
  ASSUMPTION, not a published price; shares are what the findings use, and they are robust to it).
  A model MODEL_X does not name is not counted (never guessed).

ONE MESSAGE, ONE COUNT, ACROSS FILES. A continued/resumed session copies its history into a NEW
jsonl, so the same assistant message.id sits in two files (one measured week: 57,736 messages, one
4,475-call session wholly contained in its continuation). `scan()` dedupes by message.id over the
WHOLE scan, newest file first, so the live continuation owns the shared history (its first call is
the original's first call) and a fully contained copy drops out; `copies` counts what it dropped.
A continuation copies its SUBAGENT transcripts too (<session>/subagents/agent-<id>.jsonl, same
filename under the new session), so results are keyed by parent session + file (`session_key()`),
never the bare filename: keyed by `agent-<id>`, the all-copies older file overwrote the live one
and BOTH dropped.

JUDGEMENTS (pure; each a finding string, both directions in the selftest):
  `judge()`  live-big       a main session touched in the last 24h whose latest context >= block.
             ceiling-blind  a context-ceiling hook is ARMED (an "armed" row in its log, read by
                            `read_ceiling_log()`) and a session crossed `block` after that with NO
                            log row for it -- the hook fails open on any exit but 2, so "never
                            fired" and "never needed" look identical from inside it; this reader is
                            the second witness. It proves the hook RAN for that session (any row
                            clears it), not that its blocking half is registered.
             concentration  one main session >= CONCENTRATION of the window's weight.
  `floor()`  floor-rise     the latest week's median FIRST-call context (main sessions) is over
                            FLOOR_RISE above the pooled median of the FLOOR_WEEKS weeks before it.
                            The floor is what every call re-reads (harness + MCP tool schemas +
                            memory files + hooks' injected context).

Never a crash into exit 1 ("findings"): a null or junk usage field is 0, a non-JSON line is skipped,
a file rotated mid-read keeps what was read. The transcript walk is mcp-catalog's `due_files`
(mcp_catalog.transcript_cache), the same walk its usage meter uses; it is imported lazily, so the
pure functions and `scan_file` need nothing beyond the stdlib.

Usage:  transcript_tokens.py --selftest        (exit 0 OK, 1 a case failed)
"""
from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import sys

PROJECTS = pathlib.Path.home() / ".claude" / "projects"
#: The context-ceiling line; the same env name the ceiling hook reads, so both sides agree.
BLOCK = int(os.environ.get("CONTEXT_CEILING_BLOCK", "400000"))
CONCENTRATION = 0.40
#: Floor watch: weekly buckets of first-call context; the latest vs the pooled weeks before it.
FLOOR_WEEKS = 4
FLOOR_RISE = 0.10
FLOOR_MIN_N, FLOOR_BASE_MIN_N = 5, 10   # fewer sessions than this is no median worth a finding
MODEL_X = {"opus": 1.0, "sonnet": 0.6, "haiku": 0.2, "fable": 3.0}


def model_x(model: str) -> float | None:
    m = (model or "").lower()
    return next((v for k, v in MODEL_X.items() if k in m), None)


def n(u: dict, k: str) -> int:
    """A usage field as an int. `null` and junk are 0 -- one malformed row must not crash a
    detector into exit 1, which reads as FINDINGS."""
    try:
        return int(u.get(k) or 0)
    except (TypeError, ValueError):
        return 0


def weight(u: dict, mx: float) -> float:
    return mx * (n(u, "input_tokens") + 2 * n(u, "cache_creation_input_tokens")
                 + 0.1 * n(u, "cache_read_input_tokens") + 5 * n(u, "output_tokens"))


def parse_ts(s: str) -> dt.datetime | None:
    try:
        return dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
    except (ValueError, AttributeError):
        return None


def scan_file(path: pathlib.Path, since: dt.datetime, seen: dict | None = None,
              block: int = BLOCK) -> dict | None:
    """One transcript -> per-session totals inside the window (and its first call, any date), or
    None when it has neither. `seen` = {message id: file} shared ACROSS files (module docstring):
    an id another file already claimed is a copy, counted in `copies` and nothing else."""
    s = {"calls": 0, "weight": 0.0, "peak": 0, "last_ctx": 0, "last_ts": None,
         "over_block": [], "sub": "subagents" in path.parts, "file": str(path),
         "first_ts": None, "first_ctx": 0, "copies": 0, "_first": None}
    seen = {} if seen is None else seen
    try:
        fh = open(path, "rb")
    except OSError:
        return None
    with fh:
        try:
            for raw in fh:
                take_row(raw, s, seen, since, block)
        except OSError:
            # A file being written or rotated mid-read: keep what was read, never crash the
            # detector into exit 1 (FINDINGS) with a traceback.
            pass
    # The floor counts this file's TRUE first main call, and only when this file owns it: a fork
    # whose opening history a newer file owns would otherwise offer a mid-session call (always
    # bigger) as its "first", pushing the floor up.
    first = s.pop("_first")
    if first and (first[2] is None or seen.get(first[2]) == s["file"]):
        s["first_ts"], s["first_ctx"] = first[0], first[1]
    return s if s["calls"] or s["first_ts"] or s["copies"] else None


def take_row(raw: bytes, s: dict, seen: dict, since: dt.datetime, block: int = BLOCK) -> None:
    if b'"usage"' not in raw or b'"assistant"' not in raw:
        return
    try:
        d = json.loads(raw)
    except ValueError:
        return
    if not isinstance(d, dict) or d.get("type") != "assistant":
        return
    m = d.get("message") or {}
    if not isinstance(m, dict):
        return
    u = m.get("usage")
    mx = model_x(str(m.get("model") or ""))
    if not isinstance(u, dict) or not u or mx is None:
        return
    mid = m.get("id") or d.get("uuid")
    ts = parse_ts(str(d.get("timestamp") or ""))
    ctx = (n(u, "input_tokens") + n(u, "cache_creation_input_tokens")
           + n(u, "cache_read_input_tokens"))
    if ts is not None and not d.get("isSidechain") and (s["_first"] is None or ts < s["_first"][0]):
        s["_first"] = (ts, ctx, mid)
    if mid is not None:
        if mid in seen:        # a streamed message repeats its usage per content block; a
            if seen[mid] != s["file"]:      # continued session's file repeats it whole
                s["copies"] += 1 if ts is not None and ts >= since else 0
            return
        seen[mid] = s["file"]
    if ts is None or ts < since:
        return
    s["calls"] += 1
    s["weight"] += weight(u, mx)
    s["peak"] = max(s["peak"], ctx)
    if s["last_ts"] is None or ts >= s["last_ts"]:
        s["last_ts"], s["last_ctx"] = ts, ctx
    if ctx >= block and not d.get("isSidechain"):
        s["over_block"].append(ts)


def read_ceiling_log(path: pathlib.Path) -> tuple[dt.datetime | None, set[str]]:
    """A context-ceiling hook's JSONL log -> (first armed_at, sessions with any non-armed row).
    A row is {"action": "armed", "ts": ...} or any other action naming `transcript` and/or
    `session` (a transcript file's name is not always the payload's session_id; either clears)."""
    armed, sessions = None, set()
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return None, set()
    for ln in lines:
        try:
            r = json.loads(ln)
        except ValueError:
            continue
        if not isinstance(r, dict):
            continue
        if r.get("action") == "armed":
            t = parse_ts(str(r.get("ts", "")))
            if t and (armed is None or t < armed):
                armed = t
        else:
            for k in ("transcript", "session"):
                if r.get(k):
                    sessions.add(str(r[k]))
    return armed, sessions


def judge(sessions: dict[str, dict], now: dt.datetime, armed: dt.datetime | None,
          logged: set[str], block: int = BLOCK) -> list[str]:
    """PURE. sessions: id -> scan_file() dict."""
    f: list[str] = []
    sessions = {k: v for k, v in sessions.items() if v["calls"]}
    main = {k: v for k, v in sessions.items() if not v["sub"]}
    total = sum(v["weight"] for v in sessions.values())
    for sid, v in sorted(main.items(), key=lambda kv: -kv[1]["last_ctx"]):
        if v["last_ts"] and now - v["last_ts"] < dt.timedelta(hours=24) and v["last_ctx"] >= block:
            f.append(f"live-big: session {sid[:8]} is at {v['last_ctx'] // 1000}k context "
                     f"(ceiling {block // 1000}k) - close it, start fresh")
    if armed:
        blind = [sid for sid, v in main.items()
                 if sid not in logged and any(t >= armed for t in v["over_block"])]
        if blind:
            f.append(f"ceiling-blind: {len(blind)} session(s) crossed {block // 1000}k after the "
                     f"hook was armed with NO context-ceiling log row ({', '.join(b[:8] for b in blind[:3])})"
                     f" - the context-ceiling hook is failing open or unregistered")
    if total > 0 and main:
        sid, v = max(main.items(), key=lambda kv: kv[1]["weight"])
        share = v["weight"] / total
        if share >= CONCENTRATION:
            f.append(f"concentration: session {sid[:8]} is {share:.0%} of usage "
                     f"(peak {v['peak'] // 1000}k)")
    return f


def floor(sessions: dict[str, dict], now: dt.datetime) -> tuple[list[dict], str | None]:
    """PURE. ([{week, start, n, median}] newest first, finding or None) over main sessions'
    FIRST-call context, bucketed by the week their first call fell in (7-day bins ending now).
    The finding says what rose; attributing it (which disk file, which server) is the caller's."""
    wk = dt.timedelta(days=7)
    bins: list[list[int]] = [[] for _ in range(FLOOR_WEEKS + 1)]
    for v in sessions.values():
        t = v.get("first_ts")
        if v.get("sub") or t is None or t >= now:
            continue
        i = int((now - t) / wk)
        if i < len(bins):
            bins[i].append(v["first_ctx"])

    def med(xs: list[int]) -> int:
        return sorted(xs)[len(xs) // 2] if xs else 0
    rows = [{"week": i, "start": (now - (i + 1) * wk).date().isoformat(), "n": len(b),
             "median": med(b)} for i, b in enumerate(bins)]
    base = [x for b in bins[1:] for x in b]
    latest = bins[0]
    if len(latest) < FLOOR_MIN_N or len(base) < FLOOR_BASE_MIN_N or not med(base):
        return rows, None
    rise = med(latest) / med(base) - 1
    if rise <= FLOOR_RISE:
        return rows, None
    return rows, (f"floor-rise: median first-call context this week is {med(latest) // 1000}k "
                  f"(n={len(latest)}) vs {med(base) // 1000}k over the {FLOOR_WEEKS} weeks before "
                  f"(n={len(base)}), +{rise:.0%} - every call re-reads it")


def scan(days: int, now: dt.datetime, projects: pathlib.Path | None = None,
         block: int = BLOCK) -> tuple[dict[str, dict], int]:
    """Files touched since the LONGER of the window and the floor's weeks, NEWEST first: a
    shared message id belongs to the latest file that holds it (the live continuation).
    `files` counts the ones touched inside the window."""
    from mcp_catalog.transcript_cache import due_files  # noqa: PLC0415 -- the pure half needs no dependency
    since = now - dt.timedelta(days=days)
    cutoff = min(since, now - dt.timedelta(days=7 * (FLOOR_WEEKS + 1))).timestamp()
    out: dict[str, dict] = {}
    files = 0
    seen: dict = {}
    for p, st in due_files(PROJECTS if projects is None else projects, cutoff):
        files += 1 if st.st_mtime >= since.timestamp() else 0
        s = scan_file(p, since, seen, block)
        if s:
            out[session_key(p, out)] = s
    return out, files


def session_key(p: pathlib.Path, out: dict) -> str:
    """A main transcript is keyed by its session id (a ceiling log's key). A subagent file is
    keyed by its PARENT session too (module docstring). Any other collision falls back to the full
    path, never an overwrite."""
    k = f"{p.parent.parent.name}/{p.stem}" if "subagents" in p.parts else p.stem
    return k if k not in out else str(p)


def selftest() -> list[str]:
    import transcript_tokens_selftest  # noqa: PLC0415
    return transcript_tokens_selftest.run()


if __name__ == "__main__":
    if sys.argv[1:] != ["--selftest"]:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        raise SystemExit(2)
    sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
    fails = selftest()
    for x in fails:
        print(f"FAIL {x}")
    print(f"transcript_tokens selftest: {'OK' if not fails else f'FAIL ({len(fails)} failed)'}")
    raise SystemExit(1 if fails else 0)
