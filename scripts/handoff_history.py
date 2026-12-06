#!/usr/bin/env python3
"""handoff_history -- a thread note is never replaced without its previous text kept.

THE FAILURE IT EXISTS FOR. A note store keyed by the directory a note is written from (a "thread")
lets a writer standing in the wrong checkout compute the right key for the WRONG thread: one
session's note then silently REPLACES another's, and a store that keeps no history loses the old
text for good -- not stale, not archived, unrecoverable. Keying cannot fix that; history can.

TWO HALVES, both called from the note writer's write path before the state is saved:

  HISTORY  every note write that replaces or clears an existing note first appends the previous
           note (key, text, its stamp, its writer) to an append-only JSONL beside the state
           file. the writer's `--history [KEY]` reads it back (format_history).
  WARNING  when the previous note's writer is a DIFFERENT identity from the current one, a loud
           stderr block names both and recommends --thread. Never a refusal: a child that cannot
           write its note at a rollover is stuck, which costs more than one note that history
           now preserves anyway.

IDENTITY, strongest first: the desktop host session (CLAUDE_CODE_HOST_SESSION_ID -- one sidebar
session, stable across /clear, distinct per child), then the CLI session (CLAUDE_CODE_SESSION_ID,
which a /clear may renew, so it can over-warn), then the resolved cwd. Two writers are compared on
the strongest kind BOTH carry. The cwd alone would NOT have caught the incident -- the child stood
in the very checkout the orchestrator writes from -- which is why the session ids come first.
A note written before this module carries no writer: that is "unknown", and unknown never warns.

THE BOUND: the file is compacted when it passes HISTORY_MAX_B (1 MiB). Compaction keeps the
newest HISTORY_PER_KEY (20) entries per key; if the kept set is still over HISTORY_TRIM_B
(512 KiB), the oldest entries estate-wide go next until it fits. So the file never holds much
more than 1 MiB, and every key keeps its 20 newest replaced notes unless the estate as a whole
is writing past half a MiB of distinct notes.

KNOWN LIMIT: compaction is read-filter-replace without a lock; a line another session appends
between the read and the os.replace is lost. Compaction runs about once per MiB of note churn,
so the window is small and stated rather than locked.
"""
from __future__ import annotations

import json
import os
import pathlib
import tempfile
from typing import Any, Mapping

HISTORY_PER_KEY = 20
HISTORY_MAX_B = 1 << 20
HISTORY_TRIM_B = HISTORY_MAX_B // 2
#: Identity kinds, strongest first (see the module docstring).
ID_KINDS = ("host", "session", "cwd")


def history_path(state: pathlib.Path, env: Mapping[str, str] | None = None,
                 env_name: str = "HANDOFF_HISTORY") -> pathlib.Path:
    """$<env_name> (the caller names its own variable), else `<state stem>.history.jsonl` beside
    the state file -- so a selftest that points the state at a temp dir can never append to the
    real history."""
    env = os.environ if env is None else env
    override = env.get(env_name)
    return pathlib.Path(override) if override else state.with_name(state.stem + ".history.jsonl")


def _norm_cwd(cwd: str | os.PathLike) -> str:
    try:
        return os.path.normcase(str(pathlib.Path(cwd).resolve()))
    except OSError:
        return os.path.normcase(str(cwd))


def writer(thread: str | None = None, env: Mapping[str, str] | None = None,
           cwd: str | os.PathLike | None = None) -> dict[str, str]:
    """Who is writing this note. Empty values are dropped, so `{}` means "unknown"."""
    env = os.environ if env is None else env
    w = {"host": env.get("CLAUDE_CODE_HOST_SESSION_ID", ""),
         "session": env.get("CLAUDE_CODE_SESSION_ID", ""),
         "cwd": _norm_cwd(cwd if cwd is not None else os.getcwd()),
         "thread_flag": thread or ""}
    return {k: str(v) for k, v in w.items() if v}


def same_writer(a: Mapping[str, Any] | None, b: Mapping[str, Any] | None) -> bool | None:
    """True / False on the strongest identity kind both carry; None when they share none."""
    for kind in ID_KINDS:
        if (a or {}).get(kind) and (b or {}).get(kind):
            return a[kind] == b[kind]
    return None


def describe(w: Mapping[str, Any] | None) -> str:
    parts = [f"{k}={w[k]}" for k in (*ID_KINDS, "thread_flag") if (w or {}).get(k)]
    return " ".join(parts) or "unknown writer (note predates writer stamps)"


def read(path: pathlib.Path) -> list[dict]:
    """Every parseable line, oldest first. A torn or corrupt line is skipped, never fatal."""
    try:
        raw = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return []
    out = []
    for ln in raw:
        try:
            d = json.loads(ln)
        except ValueError:
            continue
        if isinstance(d, dict) and d.get("key"):
            out.append(d)
    return out


def compact(path: pathlib.Path, per_key: int = HISTORY_PER_KEY,
            trim_b: int = HISTORY_TRIM_B) -> int:
    """Rewrite to the bound (newest `per_key` per key, then oldest-first until under `trim_b`).
    Returns the number of entries dropped."""
    rows = read(path)
    seen: dict[str, int] = {}
    kept: list[dict] = []
    for d in reversed(rows):                          # newest first
        seen[d["key"]] = seen.get(d["key"], 0) + 1
        if seen[d["key"]] <= per_key:
            kept.append(d)
    lines = [json.dumps(d, ensure_ascii=False) for d in reversed(kept)]   # oldest first again
    size = sum(len(x.encode("utf-8")) + 1 for x in lines)
    while lines and size > trim_b:
        size -= len(lines.pop(0).encode("utf-8")) + 1
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=path.name, suffix=".tmp")
    with os.fdopen(fd, "w", encoding="utf-8", newline="") as fh:
        fh.write("".join(x + "\n" for x in lines))
    os.replace(tmp, path)
    return len(rows) - len(lines)


def archive(path: pathlib.Path, entry: dict, max_b: int = HISTORY_MAX_B, **bound: int) -> None:
    """Append one entry; compact when the file passes `max_b`. Raises on an unwritable path --
    the caller decides how loudly to fail."""
    path.parent.mkdir(parents=True, exist_ok=True)
    # A torn last line (a writer killed mid-append) has no newline; appending straight onto it
    # would fuse THIS entry into the corrupt line and lose it too. Start a fresh line instead.
    torn = False
    if path.exists() and path.stat().st_size:
        with path.open("rb") as fh:
            fh.seek(-1, os.SEEK_END)
            torn = fh.read(1) != b"\n"
    with path.open("a", encoding="utf-8", newline="") as fh:
        fh.write(("\n" if torn else "") + json.dumps(entry, ensure_ascii=False) + "\n")
    if path.stat().st_size > max_b:
        try:
            compact(path, **bound)
        except OSError:
            # The entry already LANDED; only the trim failed (on Windows, os.replace over a file
            # another session holds open). The next write past the bound retries it.
            pass


def on_write(path: pathlib.Path, key: str, prev: Mapping[str, Any] | None, new_text: str,
             me: Mapping[str, str], now_iso: str, cli: str = "the note writer") -> list[str]:
    """Archive `prev` (if a note is being replaced or cleared) and return the stderr lines the
    caller prints; `cli` is the writer's command as the operator types it (its --history,
    --thread and --note flags are named in the warning). Never raises: a history that cannot be written says so and echoes the old
    text to stderr, so it at least lands in the writer's transcript."""
    old = str((prev or {}).get("text", "")).strip()
    if not old or old == new_text:
        return []                                     # nothing would be lost
    by = (prev or {}).get("by") or {}
    entry = {"key": key, "text": old, "at": (prev or {}).get("at", ""), "by": by,
             "archived_at": now_iso, "archived_by": dict(me),
             "action": "replaced" if new_text else "cleared"}
    out: list[str] = []
    kept = True
    try:
        archive(path, entry)
    except Exception as exc:                          # noqa: BLE001 -- the note write must proceed
        out += [f"{cli}: HISTORY NOT WRITTEN ({type(exc).__name__}: {exc!s:.80}) -- "
                f"the previous note for {key} is about to be lost; its text follows:", old]
        kept = False
    if same_writer(by, me) is False:
        out += [f"{cli}: WARNING -- the note for {key} was last written by a "
                "DIFFERENT writer, and this write replaces it.",
                f"  previous: {describe(by)} at {entry['at'] or '?'}",
                f"  you:      {describe(me)}",
                (f"  its text is kept: {cli} --history {key}" if kept
                 else "  its text was NOT kept -- it is printed above; restore it by hand"),
                "  If this is not your thread, rerun from your OWN worktree or pass "
                "--thread <your-thread>, then restore theirs with --note <text> --thread "
                f"{key}. (After a /clear in your own thread, ignore this.)"]
    return out


def format_history(key: str, current: Mapping[str, Any] | None, rows: list[dict]) -> list[str]:
    """`--history KEY`: the current note, then every archived one for KEY, newest first."""
    mine = [d for d in rows if d.get("key") == key]
    out = [f"=== {key}: current note ===",
           (f"[{(current or {}).get('at', '?')} by {describe((current or {}).get('by'))}] "
            f"{current['text']}") if (current or {}).get("text") else "(none set)"]
    for n, d in enumerate(reversed(mine), 1):
        out += [f"--- {n}. written {d.get('at') or '?'} by {describe(d.get('by'))}; "
                f"{d.get('action', 'replaced')} {d.get('archived_at', '?')} by "
                f"{describe(d.get('archived_by'))}", str(d.get("text", ""))]
    out.append(f"handoff-history: {len(mine)} archived note(s) for {key} "
               f"(bound: newest {HISTORY_PER_KEY} per key, file compacted past "
               f"{HISTORY_MAX_B // 1024} KiB)")
    return out


def selftest() -> list[str]:
    f: list[str] = []
    a = {"host": "H-A", "session": "S-A", "cwd": "c:\\repo"}
    # IDENTITY, both directions. The incident shape: same cwd, different host session -> False.
    if same_writer(a, {"host": "H-B", "session": "S-B", "cwd": "c:\\repo"}) is not False:
        f.append("two host sessions in the SAME checkout read as one writer (the 11-30 incident)")
    if same_writer(a, {"host": "H-A", "session": "S-NEW", "cwd": "c:\\repo"}) is not True:
        f.append("one host session after a /clear (new CLI session id) read as a different writer")
    if same_writer({"cwd": "c:\\x"}, {"session": "S", "cwd": "c:\\y"}) is not False:
        f.append("cwd fallback did not separate two directories")
    if same_writer({}, a) is not None or same_writer({"host": "H"}, {"session": "S"}) is not None:
        f.append("writers with no shared identity kind were not 'unknown'")
    w = writer("t", env={"CLAUDE_CODE_HOST_SESSION_ID": "H", "CLAUDE_CODE_SESSION_ID": ""}, cwd=".")
    if w.get("host") != "H" or "session" in w or w.get("thread_flag") != "t" or not w.get("cwd"):
        f.append(f"writer() did not stamp host/cwd/thread or kept an empty session: {w}")
    if history_path(pathlib.Path("/x/session-handoff.json"), env={}).name != \
            "session-handoff.history.jsonl" or history_path(
                pathlib.Path("/x/s.json"), env={"MY_HISTORY": "/y/h.jsonl"}, env_name="MY_HISTORY") \
            != pathlib.Path("/y/h.jsonl"):
        f.append("history_path is not beside the state file, or ignores the named env variable")

    with tempfile.TemporaryDirectory() as td:
        p = pathlib.Path(td) / "h.jsonl"
        prev = {"text": "ORCH NOTE", "at": "2026-11-30T21:00:00", "by": a}
        child = {"host": "H-CHILD", "cwd": "c:\\repo"}
        warn = on_write(p, "repo:main", prev, "CHILD NOTE", child, "2026-11-30T22:20:00")
        if not any("DIFFERENT writer" in x for x in warn) or not any("H-CHILD" in x for x in warn):
            f.append(f"a cross-writer overwrite did not warn naming both writers: {warn}")
        kept = read(p)
        if [d["text"] for d in kept] != ["ORCH NOTE"] or kept[0]["by"] != a:
            f.append(f"history did not keep the replaced text and its writer: {kept}")
        mine = {"text": "CHILD NOTE", "at": "2026-11-30T22:20:00", "by": child}
        same = on_write(p, "repo:main", mine, "CHILD NOTE v2", child, "2026-11-30T22:30:00")
        if same:
            f.append(f"a same-writer rewrite warned: {same}")
        if len(read(p)) != 2:
            f.append("a same-writer rewrite was not archived too")
        if on_write(p, "k", prev, "ORCH NOTE", a, "t") or on_write(p, "k", None, "x", a, "t"):
            f.append("an identical rewrite or a first write produced output")
        on_write(p, "k", {"text": "old"}, "", a, "t")
        if read(p)[-1].get("action") != "cleared" or len(read(p)) != 3:
            f.append("clearing a note did not archive it as 'cleared'")
        legacy = on_write(p, "k", {"text": "pre-stamp", "at": "x"}, "new", a, "t")
        if any("DIFFERENT" in x for x in legacy):
            f.append("a note with no writer stamp (unknown) warned as a different writer")
        cur = {"text": "CHILD NOTE v2", "by": child}
        txt = "\n".join(format_history("repo:main", cur, read(p)))
        if "ORCH NOTE\n" not in txt or txt.index("CHILD NOTE\n") > txt.index("ORCH NOTE\n") \
                or "2 archived note(s) for repo:main" not in txt or "CHILD NOTE v2" not in txt:
            f.append(f"--history did not list the key's archived notes newest first: {txt}")
        # A HISTORY THAT CANNOT BE WRITTEN must say so and still hand the old text to stderr.
        bad = on_write(pathlib.Path(td) / "h.jsonl" / "nope", "k", prev, "y", a, "t")
        if not bad or "HISTORY NOT WRITTEN" not in bad[0] or "ORCH NOTE" not in bad:
            f.append(f"an unwritable history failed silently: {bad}")
        bad = on_write(pathlib.Path(td) / "h.jsonl" / "nope", "k", prev, "y", child, "t")
        if not any("NOT kept" in x for x in bad) or any("text is kept" in x for x in bad):
            f.append(f"a cross-writer warning claimed history kept a note it failed to write: {bad}")

        # THE BOUND, both kinds: per key, then estate-wide size.
        q = pathlib.Path(td) / "b.jsonl"
        for i in range(30):
            archive(q, {"key": "hot", "text": f"n{i}"}, max_b=1 << 30)
        archive(q, {"key": "cold", "text": "only"}, max_b=1 << 30)
        dropped = compact(q, per_key=20, trim_b=1 << 30)
        rows = read(q)
        hot = [d["text"] for d in rows if d["key"] == "hot"]
        if dropped != 10 or hot != [f"n{i}" for i in range(10, 30)] or rows[-1]["text"] != "only":
            f.append(f"per-key compaction did not keep the newest 20 of 30 (dropped {dropped})")
        compact(q, per_key=20, trim_b=200)
        if q.stat().st_size > 200 or read(q)[-1]["text"] != "only":
            f.append("size trim did not bound the file or dropped the NEWEST entry first")
        q.write_text('{"key":"k","text":"ok"}\nnot json\n{"torn', encoding="utf-8")
        if [d["text"] for d in read(q)] != ["ok"]:
            f.append("a corrupt line made the history unreadable")
        archive(q, {"key": "k", "text": "x" * 300}, max_b=100, per_key=20, trim_b=1 << 30)
        if len(read(q)) != 2 or "not json" in q.read_text(encoding="utf-8"):
            f.append("passing max_b did not trigger compaction (or compaction lost entries)")
    return f


if __name__ == "__main__":
    import sys
    if "--selftest" in sys.argv:
        _fails = selftest()
        for _x in _fails:
            print(f"  SELFTEST FAIL: {_x}")
        print(f"handoff-history: selftest {'FAILED' if _fails else 'OK'}")
        sys.exit(1 if _fails else 0)
    print("handoff_history is a library (history_path, on_write, read, format_history); --selftest", file=sys.stderr)
    sys.exit(2)
