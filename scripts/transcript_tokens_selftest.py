"""transcript_tokens' selftest: each judgement both directions, the cross-file dedupe, the floor.

Kept apart from the library so the library stays the size of what it does; `transcript_tokens.py
--selftest` runs `run()`. The cross-file cases need mcp-catalog (the transcript walk); every other
case is stdlib.
"""
from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import tempfile

import transcript_tokens as tt

NOW = dt.datetime(2026, 9, 24, 12, tzinfo=dt.timezone.utc)
H = dt.timedelta(hours=1)


def _row(ctx: int, ts: dt.datetime, mid: str, model: str = "claude-opus-5-5", side: bool = False) -> str:
    return json.dumps({"type": "assistant", "isSidechain": side,
                       "timestamp": ts.isoformat().replace("+00:00", "Z"),
                       "message": {"id": mid, "model": model, "usage": {
                           "input_tokens": 0, "cache_creation_input_tokens": 0,
                           "cache_read_input_tokens": ctx, "output_tokens": 10}}})


def _sess(w: float, last: int, sub: bool = False, over: tuple = (), age_h: int = 1) -> dict:
    return {"calls": 1, "weight": w, "peak": last, "last_ctx": last, "sub": sub,
            "last_ts": NOW - dt.timedelta(hours=age_h), "over_block": list(over)}


def _has(prefix: str, got: list[str]) -> bool:
    return any(x.startswith(prefix) for x in got)


def _case_scan_file(td: pathlib.Path) -> list[str]:
    f: list[str] = []
    p = td / "s.jsonl"
    p.write_text("\n".join([
        _row(100_000, NOW - 30 * 24 * H, "old"),          # outside the window
        _row(200_000, NOW - 5 * H, "a"), _row(200_000, NOW - 5 * H, "a"),   # streamed dupe
        _row(450_000, NOW - 2 * H, "b"),
        _row(999_999, NOW - H, "c", model="gpt-9"),       # unknown model: not counted
        "not json",
    ]), encoding="utf-8")
    s = tt.scan_file(p, NOW - 7 * 24 * H)
    if not s or s["calls"] != 2:
        f.append(f"window + dedupe + unknown-model filter must leave 2 calls, got {s and s['calls']}")
    elif s["peak"] != 450_000 or s["last_ctx"] != 450_000 or len(s["over_block"]) != 1:
        f.append(f"peak/last/over_block wrong: {s['peak']} {s['last_ctx']} {s['over_block']}")
    s = tt.scan_file(p, NOW - 7 * 24 * H, block=500_000)
    if not s or s["over_block"]:
        f.append("a caller's higher block must move the over-block line")
    nul = td / "nul.jsonl"
    nul.write_text(json.dumps({"type": "assistant", "timestamp": "2026-09-24T11:00:00Z",
                               "message": {"id": "z", "model": "claude-opus-5-5", "usage": {
                                   "input_tokens": None, "cache_read_input_tokens": 5,
                                   "output_tokens": "x"}}}) + "\n[1,2]\n", encoding="utf-8")
    try:
        got = tt.scan_file(nul, NOW - 24 * H)
        if not got or got["peak"] != 5:
            f.append(f"null/junk usage fields read as 0, got {got}")
    except Exception as e:                           # noqa: BLE001
        f.append(f"a null usage field RAISED {type(e).__name__}")
    if tt.scan_file(td / "absent.jsonl", NOW) is not None:
        f.append("an unreadable transcript is None, never a raise")
    return f


def _case_judge() -> list[str]:
    f: list[str] = []
    armed = NOW - 48 * H
    if not _has("live-big", tt.judge({"s1": _sess(10, 450_000), "s2": _sess(10, 100_000)}, NOW, None, set())):
        f.append("a live session over BLOCK must be named")
    if _has("live-big", tt.judge({"s1": _sess(10, 450_000), "s2": _sess(10, 1)}, NOW, None, set(), block=500_000)):
        f.append("under the caller's block is not live-big")
    if _has("live-big", tt.judge({"s1": _sess(10, 450_000, age_h=30), "s2": _sess(10, 1)}, NOW, None, set())):
        f.append("a session idle >24h is not live-big")
    if _has("live-big", tt.judge({"s1": _sess(10, 450_000, sub=True), "s2": _sess(90, 1)}, NOW, None, set())):
        f.append("a subagent file is not a session the operator can close")
    over = (NOW - 2 * H,)
    if not _has("ceiling-blind", tt.judge({"s1": _sess(10, 1, over=over), "s2": _sess(10, 1)}, NOW, armed, set())):
        f.append("over BLOCK after arming with no log row = blind")
    if _has("ceiling-blind", tt.judge({"s1": _sess(10, 1, over=over), "s2": _sess(10, 1)}, NOW, armed, {"s1"})):
        f.append("a session WITH a log row is not blind")
    if _has("ceiling-blind", tt.judge({"s1": _sess(10, 1, over=(NOW - 72 * H,)), "s2": _sess(10, 1)},
                                      NOW, armed, set())):
        f.append("crossing BLOCK BEFORE arming is not blind")
    if _has("ceiling-blind", tt.judge({"s1": _sess(10, 1, over=over), "s2": _sess(10, 1)}, NOW, None, set())):
        f.append("no armed row = the blind check cannot run, and must not accuse")
    if not _has("concentration", tt.judge({"s1": _sess(60, 1), "s2": _sess(40, 1)}, NOW, None, set())):
        f.append("60% share must be named")
    if _has("concentration", tt.judge({"s1": _sess(39, 1), "s2": _sess(31, 1), "s3": _sess(30, 1)}, NOW, None, set())):
        f.append("39% share is under the line")
    return f


def _case_ceiling_log(td: pathlib.Path) -> list[str]:
    f: list[str] = []
    lg = td / "log.jsonl"
    lg.write_text("\n".join([
        json.dumps({"action": "armed", "ts": "2026-09-25T00:00:00Z"}),
        json.dumps({"action": "armed", "ts": "2026-09-24T00:00:00Z"}),
        json.dumps({"action": "warn", "session": "abc"}),
        json.dumps({"action": "block", "session": "p1", "transcript": "file1"}),
        "[]", "junk"]), encoding="utf-8")
    a, sset = tt.read_ceiling_log(lg)
    if a != dt.datetime(2026, 9, 24, tzinfo=dt.timezone.utc) or sset != {"abc", "p1", "file1"}:
        f.append(f"ceiling log: earliest armed + session set, got {a} {sset}")
    if tt.read_ceiling_log(td / "none") != (None, set()):
        f.append("a missing log is (None, empty), never a raise")
    return f


def _touch(p: pathlib.Path, rows: list[str], age_s: int) -> None:
    p.write_text("\n".join(rows), encoding="utf-8")
    t = NOW.timestamp() - age_s
    os.utime(p, (t, t))


def _case_cross_file(td: pathlib.Path) -> list[str]:
    """ONE message, ONE count ACROSS files (a continuation copies its parent's history)."""
    f: list[str] = []
    proj = td / "proj"
    (proj / "x").mkdir(parents=True)
    old, cont = proj / "x" / "old.jsonl", proj / "x" / "cont.jsonl"
    hist = [_row(100_000, NOW - 3 * H, "m1"), _row(120_000, NOW - 2 * H, "m2")]
    _touch(old, hist, 7200)
    _touch(cont, [*hist, _row(150_000, NOW - H, "m3")], 3600)
    got, nfiles = tt.scan(7, NOW, proj)
    calls = {k: v["calls"] for k, v in got.items() if v["calls"]}
    if calls != {"cont": 3} or sum(v["copies"] for v in got.values()) != 2 or nfiles != 2:
        f.append(f"two files sharing ids must count each message ONCE, in the newest file, with 2 "
                 f"copies dropped: {calls} { {k: v['copies'] for k, v in got.items()} } files={nfiles}")
    if got.get("cont", {}).get("first_ctx") != 100_000:
        f.append("the continuation's first call must be the original's first call")
    _touch(old, [_row(100_000, NOW - 3 * H, "o1")], 7200)   # the other direction: distinct ids
    got, _ = tt.scan(7, NOW, proj)
    calls = {k: v["calls"] for k, v in got.items() if v["calls"]}
    if calls != {"cont": 3, "old": 1} or any(v["copies"] for v in got.values()):
        f.append(f"distinct ids must stay separate sessions, got {calls}")
    old.unlink()
    cont.unlink()
    sa, sb = proj / "x" / "A" / "subagents", proj / "x" / "B" / "subagents"
    sa.mkdir(parents=True)
    sb.mkdir(parents=True)
    sub_rows = [_row(50_000, NOW - 3 * H, "s1", side=True), _row(60_000, NOW - 2 * H, "s2", side=True)]
    _touch(sa / "agent-x.jsonl", sub_rows, 7200)
    _touch(sb / "agent-x.jsonl", sub_rows, 3600)
    got, _ = tt.scan(7, NOW, proj)
    calls = sum(v["calls"] for v in got.values())
    if calls != 2 or sum(v["copies"] for v in got.values()) != 2:
        f.append(f"same-named subagent copies must count 2 calls once (not 0) + 2 copies, got {calls} calls "
                 f"{ {k: v['copies'] for k, v in got.items()} }")
    for d_ in (sa, sb):
        (d_ / "agent-x.jsonl").unlink()
    fork, newer = proj / "x" / "fork.jsonl", proj / "x" / "newer.jsonl"
    open_ = [_row(90_000, NOW - 3 * H, "f1"), _row(95_000, NOW - 2.5 * H, "f2")]
    _touch(fork, [*open_, _row(210_000, NOW - 2 * H, "f3")], 7200)
    _touch(newer, [*open_, _row(99_000, NOW - H, "n3")], 3600)
    got, _ = tt.scan(7, NOW, proj)
    if got["fork"]["first_ts"] is not None or got["newer"]["first_ctx"] != 90_000:
        f.append(f"a fork must give the floor no first call (got {got['fork']['first_ctx']}), its owner "
                 f"the true one (got {got['newer']['first_ctx']})")
    if got["fork"]["calls"] != 1:
        f.append(f"the fork's own post-fork call still counts, got {got['fork']['calls']}")
    return f


def _firsts(ctx_by_week: dict[int, list[int]], sub: bool = False) -> dict[str, dict]:
    out = {}
    for wk, ctxs in ctx_by_week.items():
        for i, c in enumerate(ctxs):
            out[f"w{wk}-{i}-{sub}"] = {"sub": sub, "first_ctx": c,
                                       "first_ts": NOW - dt.timedelta(days=7 * wk + 1, hours=i)}
    return out


def _case_floor() -> list[str]:
    """FLOOR, both directions: +20% over the 4-week pool is a finding, +5% is not."""
    f: list[str] = []
    base = {1: [100_000] * 3, 2: [100_000] * 3, 3: [100_000] * 3, 4: [100_000] * 3}
    weeks, got = tt.floor(_firsts({0: [120_000] * 6, **base}), NOW)
    if not got or not got.startswith("floor-rise") or weeks[0]["median"] != 120_000:
        f.append(f"a +20% floor must be a finding, got {got} {weeks[:1]}")
    if tt.floor(_firsts({0: [105_000] * 6, **base}), NOW)[1]:
        f.append("a +5% floor is under the line")
    if tt.floor(_firsts({0: [120_000] * 3, **base}), NOW)[1]:
        f.append("3 sessions in the latest week is too few for a median finding")
    if tt.floor({**_firsts({0: [100_000] * 6, **base}), **_firsts({0: [900_000] * 9}, sub=True)}, NOW)[1]:
        f.append("subagent files are not the floor: only main sessions count")
    if tt.floor(_firsts({0: [120_000] * 6, 6: [100_000] * 20}), NOW)[1]:
        f.append("sessions older than the baseline weeks must not form the baseline")
    return f


def _case_weight() -> list[str]:
    f: list[str] = []
    u = {"input_tokens": 10, "cache_creation_input_tokens": 10, "cache_read_input_tokens": 100, "output_tokens": 2}
    if tt.weight(u, 1.0) != 10 + 20 + 10 + 10:
        f.append(f"weight formula: input x1 + write x2 + read x0.1 + output x5, got {tt.weight(u, 1.0)}")
    if tt.model_x("claude-sonnet-5-5") != 0.6 or tt.model_x("gpt-9") is not None or tt.model_x("") is not None:
        f.append("model multiplier: a named family maps, an unknown one is None (never guessed)")
    return f


def run() -> list[str]:
    with tempfile.TemporaryDirectory() as d:
        td = pathlib.Path(d)
        return (_case_weight() + _case_scan_file(td) + _case_judge() + _case_ceiling_log(td)
                + _case_cross_file(td) + _case_floor())
