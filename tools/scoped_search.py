#!/usr/bin/env python3
"""scoped_search -- search MANY git checkouts at once: tracked files only, bounded, no orphans.

WHY. A recursive grep / rg / find over a folder of checkouts walks everything under it: untracked
worktrees, build output, quarantined trees, other people's clones. On Windows, killing the shell
that started it does not kill it (grandchildren survive their parent), so a search the caller gave
up on keeps the disk and the antivirus busy for as long as the tree is big. `git grep` already
searches only a checkout's TRACKED files and can search a ref (`origin/main`) without touching the
working tree; what it lacks is "every checkout I care about, bounded, and dead when I am dead".
This is that, and nothing else: no index, no daemon, no filesystem walk.

    scoped_search.py PATTERN --config repos.json [--root DIR] [options]
    scoped_search.py PATTERN --root DIR --repos a,b,c [options]
    scoped_search.py --list --config repos.json        # the checkouts it would search
    scoped_search.py --selftest

OPTIONS
    -i                 ignore case            -F / -E / -w   fixed / extended / whole word
    --path SPEC        a git pathspec, repeatable (`'*.py'`, `docs/`, `':!tests'`)
    --repo GLOB        keep checkouts whose NAME matches, repeatable (fnmatch, case-insensitive)
    --where KEY=V1,V2  keep config entries whose KEY is one of the values, repeatable
    --ref REF          search REF (e.g. origin/main) instead of the working tree
    --jobs N           checkouts searched at once (1-4, default 3)
    --timeout S        per checkout (default 30)
    --max-results N    total lines printed (default 500); the rest is COUNTED, never dropped silently
    --json             one JSON object on stdout instead of lines

CONFIG (JSON). {"root": DIR, "repos": [ENTRY, ...]}, or a bare list of entries. An ENTRY is a path
string or an object: its path is the first of "path" / "checkout" present (null = not checked out,
skipped), its name is "name" / "repo" / the path's last component. A relative path resolves against
--root, else the config's "root", else the config file's directory. --list-key picks another list
key. SCOPED_SEARCH_CONFIG names a default config file.

OUTPUT. `name/path:line:text` per hit, then `truncated: N more` when the cap cut lines, then each
checkout that could not be searched (`could not look: name: why`) and a summary line, on stderr.

EXIT. 0 = hits, every checkout searched. 1 = no hits, every checkout searched. 2 = could not look:
a checkout missing, not a git repository, timed out, or git failed -- each named; hits found in the
rest are still printed, but the run is never reported clean.

NO ORPHANS. Windows: before it starts any git, this process joins a Job Object with
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE; every child inherits the job, and the only handle to it is this
process's own (not inheritable), so when this process ends -- exit, crash, TerminateProcess -- the
kernel kills every git it started. Each git also gets its own nested kill-on-close job, so a
per-checkout timeout kills the whole tree under it (a grandchild holding the output pipe included),
and the pipe is read against a deadline, so no child can hang the run. git is run as the real
binary in `git --exec-path`, not the `cmd\\git.exe` launcher. POSIX: each git leads its own process
group (killed as a group on timeout and when done) and, on Linux, gets PR_SET_PDEATHSIG=SIGKILL.
macOS has no death signal: a SIGKILLed caller there can leave a running git -- named, not hidden.
If the Job Object cannot be made the run refuses (exit 2) rather than search unprotected.

TEST HOOK. SCOPED_SEARCH_GIT, a JSON list, replaces the git command (the selftest's slow stand-in).

Stdlib only.
"""
from __future__ import annotations

import argparse
import concurrent.futures as cf
import fnmatch
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import queue
import signal
import threading
import time

DEFAULT_JOBS, MAX_JOBS = 3, 4
DEFAULT_TIMEOUT_S = 30.0
DEFAULT_MAX_RESULTS = 500
MAX_LINE = 300
EXIT_HITS, EXIT_NONE, EXIT_BLIND = 0, 1, 2

_JOB = None  # this process's own Windows Job Object; lives exactly as long as this process
_K32 = None


def _kernel32():
    """kernel32 with the job-object prototypes declared once (Windows only)."""
    global _K32
    if _K32 is None:
        import ctypes
        from ctypes import wintypes
        k = ctypes.WinDLL("kernel32", use_last_error=True)
        k.CreateJobObjectW.restype = wintypes.HANDLE
        k.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
        k.SetInformationJobObject.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
        k.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
        k.TerminateJobObject.argtypes = [wintypes.HANDLE, wintypes.UINT]
        k.CloseHandle.argtypes = [wintypes.HANDLE]
        k.GetCurrentProcess.restype = wintypes.HANDLE
        _K32 = k
    return _K32


def kill_on_close_job(process_handle: int | None = None) -> int:
    """A new Job Object with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE holding `process_handle` (this
    process when None). Its handle is not inheritable, so the job dies with its last holder.
    A process already in a job joins this one as a NESTED job (Windows 8+). Raises OSError."""
    import ctypes
    from ctypes import wintypes
    k32 = _kernel32()

    class _Basic(ctypes.Structure):
        _fields_ = [("PerProcessUserTimeLimit", ctypes.c_int64), ("PerJobUserTimeLimit", ctypes.c_int64),
                    ("LimitFlags", wintypes.DWORD), ("MinimumWorkingSetSize", ctypes.c_size_t),
                    ("MaximumWorkingSetSize", ctypes.c_size_t), ("ActiveProcessLimit", wintypes.DWORD),
                    ("Affinity", ctypes.c_size_t), ("PriorityClass", wintypes.DWORD),
                    ("SchedulingClass", wintypes.DWORD)]

    class _Io(ctypes.Structure):
        _fields_ = [(n, ctypes.c_ulonglong) for n in (
            "ReadOperationCount", "WriteOperationCount", "OtherOperationCount",
            "ReadTransferCount", "WriteTransferCount", "OtherTransferCount")]

    class _Ext(ctypes.Structure):
        _fields_ = [("BasicLimitInformation", _Basic), ("IoInfo", _Io),
                    ("ProcessMemoryLimit", ctypes.c_size_t), ("JobMemoryLimit", ctypes.c_size_t),
                    ("PeakProcessMemoryUsed", ctypes.c_size_t), ("PeakJobMemoryUsed", ctypes.c_size_t)]

    job = k32.CreateJobObjectW(None, None)      # NULL attributes: the handle is NOT inheritable
    if not job:
        raise OSError(ctypes.get_last_error(), "CreateJobObjectW failed")
    info = _Ext()
    info.BasicLimitInformation.LimitFlags = 0x2000          # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    target = k32.GetCurrentProcess() if process_handle is None else process_handle
    if not k32.SetInformationJobObject(job, 9, ctypes.byref(info), ctypes.sizeof(info)) \
            or not k32.AssignProcessToJobObject(job, target):   # 9 = ExtendedLimitInformation
        err = ctypes.get_last_error()
        k32.CloseHandle(job)
        raise OSError(err, "could not place the process in a kill-on-close job")
    return job


def isolate() -> None:
    """Put THIS process in a kill-on-close job before any git starts (Windows): every child
    inherits it, so a caller killing this process kills the whole search. Raises OSError."""
    global _JOB
    if os.name == "nt" and _JOB is None:
        _JOB = kill_on_close_job()             # never closed: its lifetime is this process's


def _child_setup() -> None:
    """POSIX preexec: die with the parent (Linux only; elsewhere a no-op)."""
    if sys.platform.startswith("linux"):
        import ctypes
        import signal
        ctypes.CDLL(None, use_errno=True).prctl(1, signal.SIGKILL)   # PR_SET_PDEATHSIG


def git_command() -> list[str]:
    """The real git binary, not the Windows launcher that would leave its child holding the pipe."""
    hook = os.environ.get("SCOPED_SEARCH_GIT")
    if hook:
        return list(json.loads(hook))
    if os.name == "nt":
        try:
            core = subprocess.run(["git", "--exec-path"], capture_output=True, text=True,
                                  timeout=10).stdout.strip()
            exe = pathlib.Path(core) / "git.exe"
            if exe.is_file():
                return [str(exe)]
        except (OSError, subprocess.SubprocessError):
            pass
    return ["git"]


# ------------------------------------------------------------------ checkouts

def load_checkouts(config: str | None, root: str | None, repos: str | None, where: list[str],
                   list_key: str = "repos") -> list[dict]:
    """-> [{name, path}] in config order. Pure apart from reading the config file."""
    entries: list = []
    base = pathlib.Path(root) if root else None
    if config:
        cfg_path = pathlib.Path(config)
        data = json.loads(cfg_path.read_text(encoding="utf-8-sig"))
        if isinstance(data, dict):
            entries = list(data.get(list_key) or [])
            if base is None and data.get("root"):
                base = pathlib.Path(str(data["root"]))
        else:
            entries = list(data)
        base = base or cfg_path.resolve().parent
    if repos:
        entries += [r.strip() for r in repos.split(",") if r.strip()]
    base = base or pathlib.Path.cwd()
    conds = []
    for w in where:
        key, _, vals = w.partition("=")
        conds.append((key, {v.strip() for v in vals.split(",")}))
    out: list[dict] = []
    for e in entries:
        if isinstance(e, str):
            e = {"path": e}
        if not isinstance(e, dict):
            continue
        if any(str(e.get(k)) not in vs for k, vs in conds):
            continue
        rel = e.get("path", e.get("checkout"))
        if not rel:
            continue                            # null: not checked out here
        p = pathlib.Path(str(rel))
        p = p if p.is_absolute() else base / p
        name = str(e.get("name") or e.get("repo") or p.name)
        out.append({"name": name, "path": str(p)})
    seen: set[str] = set()
    return [c for c in out if not (c["name"] in seen or seen.add(c["name"]))]


def select(checkouts: list[dict], globs: list[str]) -> list[dict]:
    if not globs:
        return checkouts
    return [c for c in checkouts if any(fnmatch.fnmatch(c["name"].lower(), g.lower()) for g in globs)]


# ------------------------------------------------------------------ search

def grep_argv(pattern: str, *, ignore_case=False, fixed=False, extended=False, word=False,
              ref: str | None = None, paths: list[str] | None = None) -> list[str]:
    a = ["grep", "-n", "-I", "-z", "--no-color"]
    a += ["-i"] if ignore_case else []
    a += ["-F"] if fixed else ["-E"] if extended else []
    a += ["-w"] if word else []
    a += ["-e", pattern]
    a += [ref] if ref else []
    return a + ["--"] + list(paths or [])


def parse_hit(raw: bytes, ref: str | None) -> tuple[str, int, str] | None:
    """`path\\0line\\0text` (git grep -n -z) -> (path, line, text); a ref's `REF:` prefix removed."""
    parts = raw.rstrip(b"\r\n").split(b"\0", 2)
    if len(parts) != 3:
        return None
    path = parts[0].decode("utf-8", "replace")
    if ref and path.startswith(ref + ":"):
        path = path[len(ref) + 1:]
    try:
        line = int(parts[1])
    except ValueError:
        return None
    text = parts[2].decode("utf-8", "replace")
    return path, line, (text if len(text) <= MAX_LINE else text[:MAX_LINE] + "...")


class _Child:
    """One git process and EVERYTHING it starts, killable as a unit. Windows: the child goes into
    its own kill-on-close job, nested in this process's job, so `kill_tree` (TerminateJobObject)
    takes any grandchild that holds the output pipe, and `close` takes stragglers. POSIX: the child
    leads its own process group (killpg) and, on Linux, dies with this process (PDEATHSIG)."""

    def __init__(self, argv: list[str], cwd: str, err) -> None:
        kw: dict = {"cwd": cwd, "stdout": subprocess.PIPE, "stderr": err, "stdin": subprocess.DEVNULL}
        if os.name == "nt":
            kw["creationflags"] = 0x08000000      # CREATE_NO_WINDOW
        else:
            kw["preexec_fn"] = _child_setup
            kw["start_new_session"] = True
        self.p = subprocess.Popen(argv, **kw)
        self.job = None
        if os.name == "nt":
            try:
                self.job = kill_on_close_job(int(self.p._handle))
            except OSError:
                self.p.kill()
                self.p.wait()
                raise

    def kill_tree(self) -> None:
        try:
            if self.job is not None:
                _kernel32().TerminateJobObject(self.job, 1)
            elif os.name != "nt":
                os.killpg(self.p.pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            self.p.kill()
        except OSError:
            pass

    def close(self) -> None:
        """Release the tree: whatever is still running in it dies (it has no work left to do)."""
        if self.job is not None:
            _kernel32().CloseHandle(self.job)     # kill-on-close: stragglers die here
            self.job = None
        elif os.name != "nt":
            try:
                os.killpg(self.p.pid, signal.SIGKILL)
            except OSError:
                pass


def _collect(c: dict, child: _Child, err, timeout: float, keep: int, ref: str | None) -> dict:
    """Read one checkout's output: keep the first `keep` hits, count the rest. The pipe is drained
    by a daemon thread so a deadline always holds: past `timeout` the whole tree is killed and the
    checkout reported timed out, even if something still holds the pipe open."""
    p = child.p
    lines: queue.Queue = queue.Queue()

    def pump() -> None:
        try:
            for raw in p.stdout:
                lines.put(raw)
        except (OSError, ValueError):
            pass
        finally:
            lines.put(None)
    threading.Thread(target=pump, daemon=True).start()
    deadline = time.monotonic() + timeout
    hits: list[tuple[str, int, str]] = []
    count, timed_out = 0, False
    while True:
        left = deadline - time.monotonic()
        if left <= 0:
            timed_out = True
            child.kill_tree()
            break
        try:
            raw = lines.get(timeout=left)
        except queue.Empty:
            continue
        if raw is None:
            break
        hit = parse_hit(raw, ref)
        if hit is None:
            continue
        count += 1
        if len(hits) < keep:
            hits.append(hit)
    try:
        rc = p.wait(timeout=5)
    except subprocess.TimeoutExpired:
        rc = None
    res = {"name": c["name"], "path": c["path"], "hits": hits, "count": count, "rc": rc, "why": None}
    if timed_out:
        res["why"] = f"timed out after {timeout:g}s"
    elif rc not in (0, 1):
        err.seek(0)
        msg = err.read().decode("utf-8", "replace").strip().splitlines()
        res["why"] = f"git exited {rc}" + (f": {msg[-1][:200]}" if msg else "")
    return res


def search(checkouts: list[dict], gargs: list[str], *, jobs=DEFAULT_JOBS, timeout=DEFAULT_TIMEOUT_S,
           max_results=DEFAULT_MAX_RESULTS, ref: str | None = None) -> dict:
    """Run git grep in every checkout, at most `jobs` at once. Children start from THIS thread (the
    Linux death signal follows the thread that forked); worker threads only read their output."""
    jobs = max(1, min(MAX_JOBS, int(jobs)))
    git = git_command()
    t0 = time.monotonic()
    results: dict[str, dict] = {}
    todo = list(checkouts)
    with cf.ThreadPoolExecutor(max_workers=jobs) as ex:
        running: dict[cf.Future, tuple] = {}

        def launch(c: dict) -> None:
            p = pathlib.Path(c["path"])
            if not p.is_dir():
                results[c["name"]] = {**c, "hits": [], "count": 0, "why": "missing (no such directory)"}
                return
            if not (p / ".git").exists():
                results[c["name"]] = {**c, "hits": [], "count": 0, "why": "not a git checkout (no .git)"}
                return
            err = tempfile.TemporaryFile()
            try:
                child = _Child(git + gargs, c["path"], err)
            except OSError as e:
                err.close()
                results[c["name"]] = {**c, "hits": [], "count": 0, "why": f"git could not start ({e})"}
                return
            running[ex.submit(_collect, c, child, err, timeout, max_results, ref)] = (c, err, child)

        while todo or running:
            while todo and len(running) < jobs:
                launch(todo.pop(0))
            if not running:
                continue
            done, _ = cf.wait(list(running), return_when=cf.FIRST_COMPLETED)
            for fut in done:
                c, err, child = running.pop(fut)
                try:
                    results[c["name"]] = fut.result()
                except Exception as e:  # noqa: BLE001 -- a reader that died is a checkout not looked at
                    results[c["name"]] = {**c, "hits": [], "count": 0, "why": f"reader failed ({e!r})"}
                finally:
                    child.close()
                    err.close()
    ordered = [results[c["name"]] for c in checkouts if c["name"] in results]
    shown, more = [], 0
    for r in ordered:
        for path, line, text in r["hits"]:
            if len(shown) < max_results:
                shown.append({"repo": r["name"], "path": path, "line": line, "text": text})
            else:
                more += 1
        more += max(0, r["count"] - len(r["hits"]))
    failed = [{"repo": r["name"], "why": r["why"]} for r in ordered if r.get("why")]
    total = len(shown) + more
    code = EXIT_BLIND if failed else EXIT_HITS if total else EXIT_NONE
    return {"hits": shown, "truncated": more, "total": total, "failed": failed,
            "searched": [r["name"] for r in ordered if not r.get("why")],
            "elapsed_s": round(time.monotonic() - t0, 2), "exit": code}


# ------------------------------------------------------------------ CLI

def _parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(prog="scoped_search", description=__doc__.split("\n\n")[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pattern", nargs="?")
    ap.add_argument("--config", default=os.environ.get("SCOPED_SEARCH_CONFIG"))
    ap.add_argument("--root")
    ap.add_argument("--repos", help="comma-separated checkout paths/names (relative to --root)")
    ap.add_argument("--list-key", default="repos")
    ap.add_argument("--repo", action="append", default=[], metavar="GLOB")
    ap.add_argument("--where", action="append", default=[], metavar="KEY=V1,V2")
    ap.add_argument("--path", action="append", default=[], metavar="PATHSPEC")
    ap.add_argument("--ref")
    ap.add_argument("-i", "--ignore-case", action="store_true")
    ap.add_argument("-F", "--fixed-strings", action="store_true")
    ap.add_argument("-E", "--extended-regexp", action="store_true")
    ap.add_argument("-w", "--word-regexp", action="store_true")
    ap.add_argument("--jobs", type=int, default=DEFAULT_JOBS)
    ap.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_S)
    ap.add_argument("--max-results", type=int, default=DEFAULT_MAX_RESULTS)
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    return ap


def main(argv: list[str]) -> int:
    a = _parser().parse_args(argv)
    for stream in (sys.stdout, sys.stderr):       # file text is UTF-8; a cp1252 console mangles it
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass
    if a.selftest:
        return selftest()
    if not (a.config or a.repos):
        print("scoped_search: no checkouts: pass --config FILE (or SCOPED_SEARCH_CONFIG) or --repos",
              file=sys.stderr)
        return EXIT_BLIND
    try:
        cks = select(load_checkouts(a.config, a.root, a.repos, a.where, a.list_key), a.repo)
    except (OSError, ValueError) as e:
        print(f"scoped_search: could not read the config ({e})", file=sys.stderr)
        return EXIT_BLIND
    if a.list:
        missing = [c for c in cks if not (pathlib.Path(c["path"]) / ".git").exists()]
        for c in cks:
            print(f"{c['name']}\t{c['path']}" + ("\tMISSING" if c in missing else ""))
        return EXIT_BLIND if missing or not cks else 0
    if not a.pattern:
        print("scoped_search: a PATTERN is required", file=sys.stderr)
        return EXIT_BLIND
    if not cks:
        print("scoped_search: the filters left no checkout to search", file=sys.stderr)
        return EXIT_BLIND
    try:
        isolate()
    except OSError as e:
        print(f"scoped_search: refusing to search unprotected: no kill-on-close job ({e})", file=sys.stderr)
        return EXIT_BLIND
    res = search(cks, grep_argv(a.pattern, ignore_case=a.ignore_case, fixed=a.fixed_strings,
                                extended=a.extended_regexp, word=a.word_regexp, ref=a.ref, paths=a.path),
                 jobs=a.jobs, timeout=a.timeout, max_results=max(0, a.max_results), ref=a.ref)
    if a.json:
        print(json.dumps(res))
        return res["exit"]
    out = sys.stdout
    for h in res["hits"]:
        out.write(f"{h['repo']}/{h['path']}:{h['line']}:{h['text']}\n")
    if res["truncated"]:
        out.write(f"truncated: {res['truncated']} more (raise --max-results or narrow the pattern/--path)\n")
    for f in res["failed"]:
        print(f"could not look: {f['repo']}: {f['why']}", file=sys.stderr)
    print(f"scoped_search: {res['total']} hit(s) in {len(res['searched'])} checkout(s), "
          f"{len(res['failed'])} not searched, {res['elapsed_s']}s", file=sys.stderr)
    return res["exit"]


# ------------------------------------------------------------------ selftest

def _alive(pid: int) -> bool:
    if os.name == "nt":
        import ctypes
        k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        k32.OpenProcess.restype = ctypes.c_void_p
        h = k32.OpenProcess(0x1000, False, pid)     # PROCESS_QUERY_LIMITED_INFORMATION
        if not h:
            return False
        try:
            code = ctypes.c_ulong()
            k32.GetExitCodeProcess(ctypes.c_void_p(h), ctypes.byref(code))
            return code.value == 259                # STILL_ACTIVE
        finally:
            k32.CloseHandle(ctypes.c_void_p(h))
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    try:                                            # a zombie is dead
        return pathlib.Path(f"/proc/{pid}/stat").read_text().split(")")[-1].split()[0] != "Z"
    except OSError:
        return True


_SLOW = r"""
import os, subprocess, sys, time
out = os.environ["SCOPED_SEARCH_PIDS"]
kid = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
with open(os.path.join(out, f"{os.getpid()}.pid"), "w") as f:
    f.write(f"{os.getpid()} {kid.pid}")
time.sleep(120)
"""


def _git(cwd: pathlib.Path, *args: str) -> None:
    subprocess.run(["git", "-c", "user.email=t@t", "-c", "user.name=t", "-c", "commit.gpgsign=false",
                    *args], cwd=cwd, check=True, capture_output=True)


def _fixture(td: pathlib.Path) -> pathlib.Path:
    """root/{r1,r2,r3} real repos; r1 holds an UNTRACKED needle file and an untracked nested tree."""
    root = td / "root"
    for name, files in (("r1", {"a.py": "needle one\nNEEDLE two\n", "docs/b.md": "needle in docs\n"}),
                        ("r2", {"c.txt": "x\nneedle three\n", "bin.dat": None}),
                        ("r3", {"d.txt": "nothing here\n"})):
        r = root / name
        r.mkdir(parents=True)
        _git(r, "init", "-q")
        for rel, body in files.items():
            fp = r / rel
            fp.parent.mkdir(parents=True, exist_ok=True)
            if body is None:
                fp.write_bytes(b"\x00\x01needle\x00binary")
            else:
                fp.write_text(body, encoding="utf-8")
        _git(r, "add", "-A")
        _git(r, "commit", "-qm", "init")
    (root / "r1" / "untracked.txt").write_text("needle untracked\n", encoding="utf-8")
    nested = root / "r1" / ".claude" / "worktrees" / "w"
    nested.mkdir(parents=True)
    (nested / "e.txt").write_text("needle in a nested worktree\n", encoding="utf-8")
    (root / "r1" / "a.py").write_text("needle one\nNEEDLE two\nneedle uncommitted\n", encoding="utf-8")
    cfg = {"root": str(root), "repos": [
        {"repo": "r1", "checkout": "r1", "status": "active"},
        {"repo": "r2", "checkout": "r2", "status": "active"},
        {"repo": "r3", "checkout": "r3", "status": "active"},
        {"repo": "gone", "checkout": None, "status": "archived"},
        {"repo": "old", "checkout": "r3", "status": "out-of-stack"}]}
    (td / "cfg.json").write_text(json.dumps(cfg), encoding="utf-8")
    return root


def _run(args: list[str], env: dict | None = None) -> tuple[int, str, str]:
    p = subprocess.run([sys.executable, str(pathlib.Path(__file__).resolve()), *args], capture_output=True,
                       text=True, encoding="utf-8", env={**os.environ, **(env or {})}, timeout=120)
    return p.returncode, p.stdout, p.stderr


def selftest() -> int:
    f: list[str] = []
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tds:
        td = pathlib.Path(tds)
        root = _fixture(td)
        cfg = str(td / "cfg.json")
        active = ["--config", cfg, "--where", "status=active"]

        # enumeration: config order, null checkout skipped, --where, --repo, dedupe, relative root
        cks = load_checkouts(cfg, None, None, ["status=active"])
        if [c["name"] for c in cks] != ["r1", "r2", "r3"]:
            f.append(f"enumeration: {[c['name'] for c in cks]}")
        if [c["name"] for c in load_checkouts(cfg, None, None, [])] != ["r1", "r2", "r3", "old"]:
            f.append("enumeration: a null checkout must be skipped, every other kept in order")
        if [c["name"] for c in select(cks, ["R2"])] != ["r2"]:
            f.append("select: --repo must match names case-insensitively")
        if load_checkouts(None, str(root), "r1,r2,r1", [])[1]["path"] != str(root / "r2") \
                or len(load_checkouts(None, str(root), "r1,r2,r1", [])) != 2:
            f.append("enumeration: --repos resolves against --root and dedupes")
        if parse_hit(b"origin/main:a/b.py\x0012\x00x = 1\n", "origin/main") != ("a/b.py", 12, "x = 1"):
            f.append("parse_hit: the ref prefix must be stripped")
        if parse_hit(b"a:b.txt\x003\x00t\n", None) != ("a:b.txt", 3, "t"):
            f.append("parse_hit: a colon in a file name must survive (-z)")

        # end to end through the CLI, both directions
        rc, out, err = _run(["needle", *active])
        hits = out.splitlines()
        if rc != EXIT_HITS:
            f.append(f"hits: exit {rc}, want 0 ({err.strip()[-200:]})")
        if not any(h.startswith("r1/a.py:1:needle one") for h in hits) or not any("r2/c.txt:2:" in h for h in hits):
            f.append(f"hits: expected r1/a.py:1 and r2/c.txt:2 in {hits}")
        if any("untracked" in h or "worktree" in h or "bin.dat" in h for h in hits):
            f.append(f"an untracked file, a nested worktree or a binary file was searched: {hits}")
        if not any("needle uncommitted" in h for h in hits):
            f.append("the working tree (an uncommitted edit to a tracked file) must be searched without --ref")
        rc, out, _ = _run(["needle", *active, "--ref", "HEAD"])
        if rc != EXIT_HITS or any("uncommitted" in h for h in out.splitlines()) \
                or not any(h.startswith("r1/a.py:1:") for h in out.splitlines()):
            f.append(f"--ref HEAD must search the commit, prefix stripped: {out!r}")
        rc, out, _ = _run(["needle", *active, "-i"])
        if "NEEDLE two" not in out:
            f.append("-i must ignore case")
        rc, out, _ = _run(["needle", *active, "--path", "docs/"])
        if out.splitlines() != ["r1/docs/b.md:1:needle in docs"]:
            f.append(f"--path must narrow to the pathspec: {out!r}")
        rc, out, _ = _run(["needle", *active, "--repo", "r3"])
        if rc != EXIT_NONE or out:
            f.append(f"no hits must exit 1 with empty output: rc {rc} {out!r}")
        rc, out, err = _run(["needle", *active, "--max-results", "2"])
        if len([h for h in out.splitlines() if not h.startswith("truncated:")]) != 2 \
                or "truncated: 2 more" not in out or rc != EXIT_HITS:
            f.append(f"the cap must print 2 and say 'truncated: 2 more': rc {rc} {out!r}")
        rc, out, _ = _run(["needle", *active, "--json"])
        j = json.loads(out or "{}")
        if j.get("exit") != 0 or j.get("total") != 4 or j.get("searched") != ["r1", "r2", "r3"]:
            f.append(f"--json: {j}")
        # could not look: a missing checkout is named, never clean, and hits elsewhere still print
        rc, out, err = _run(["needle", "--root", str(root), "--repos", "r1,nope"])
        if rc != EXIT_BLIND or "could not look: nope: missing" not in err or "r1/a.py" not in out:
            f.append(f"a missing checkout must exit 2, named, with r1's hits kept: rc {rc} {err!r}")
        (root / "plain").mkdir()
        rc, _, err = _run(["needle", "--root", str(root), "--repos", "plain"])
        if rc != EXIT_BLIND or "not a git checkout" not in err:
            f.append(f"a directory that is not a checkout must exit 2: {err!r}")
        rc, _, err = _run(["needle", "--root", str(root), "--repos", "r1", "--where", "status=active"])
        if rc != EXIT_BLIND or "left no checkout" not in err:
            f.append("filters that leave nothing must exit 2, never 1 (no hits) for a search that never ran")
        rc, _, err = _run(["needle"])
        if rc != EXIT_BLIND:
            f.append("no config and no --repos must exit 2")
        rc, out, _ = _run(["--list", "--config", cfg])
        if rc != EXIT_HITS or "r1\t" not in out:
            f.append(f"--list must name the checkouts: {rc} {out!r}")

        # the timeout and the NO-ORPHANS proof, with a slow stand-in for git (sleeps; no CPU)
        slow = td / "slow.py"
        slow.write_text(_SLOW, encoding="utf-8")
        pids = td / "pids"
        pids.mkdir()
        env = {"SCOPED_SEARCH_GIT": json.dumps([sys.executable, str(slow)]), "SCOPED_SEARCH_PIDS": str(pids)}
        t0 = time.monotonic()
        rc, _, err = _run(["needle", "--root", str(root), "--repos", "r1", "--timeout", "2"], env)
        if rc != EXIT_BLIND or "r1: timed out after 2s" not in err or time.monotonic() - t0 > 60:
            f.append(f"a checkout past --timeout must exit 2, named: rc {rc} {err!r}")
        for pf in list(pids.glob("*.pid")):
            pf.unlink()
        # in-process (a long-lived caller, e.g. an MCP server): a timeout must kill the TREE now,
        # not when the caller exits -- the grandchild holding the pipe included
        saved = {k: os.environ.get(k) for k in env}
        os.environ.update(env)
        try:
            res = search([{"name": "r1", "path": str(root / "r1")}], grep_argv("needle"), timeout=2)
        finally:
            for k, v in saved.items():
                os.environ.pop(k, None) if v is None else os.environ.__setitem__(k, v)
        tree = [int(x) for pf in pids.glob("*.pid") for x in pf.read_text().split()]
        deadline = time.monotonic() + 10
        while any(_alive(p) for p in tree) and time.monotonic() < deadline:
            time.sleep(0.2)
        if res["exit"] != EXIT_BLIND or len(tree) != 2 or any(_alive(p) for p in tree):
            f.append(f"a timed-out checkout's whole tree must die while the caller lives: exit "
                     f"{res['exit']}, pids {tree}, alive {[p for p in tree if _alive(p)]}")
        for p in tree:                            # tidy what a broken build left (never by name)
            if _alive(p):
                try:
                    os.kill(p, 9)
                except OSError:
                    pass
        for pf in list(pids.glob("*.pid")):
            pf.unlink()
        caller = subprocess.Popen([sys.executable, str(pathlib.Path(__file__).resolve()), "needle", "--root",
                                   str(root), "--repos", "r1,r2,r3", "--jobs", "3", "--timeout", "100"],
                                  env={**os.environ, **env}, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 30
        while len(list(pids.glob("*.pid"))) < 3 and time.monotonic() < deadline:
            time.sleep(0.2)
        started = [int(x) for pf in pids.glob("*.pid") for x in pf.read_text().split()]
        if len(started) != 6:
            f.append(f"no-orphans: expected 3 children + 3 grandchildren running, saw {len(started)} pid(s)")
        caller.kill()                             # TerminateProcess / SIGKILL: no cleanup code runs
        caller.wait()
        deadline = time.monotonic() + 10
        survivors = started
        while survivors and time.monotonic() < deadline:
            survivors = [p for p in started if _alive(p)]
            time.sleep(0.2)
        expect_all = os.name == "nt"              # Linux: the direct child only (PDEATHSIG)
        doomed = started if expect_all else [int(pf.read_text().split()[0]) for pf in pids.glob("*.pid")]
        left = [p for p in doomed if _alive(p)]
        if left:
            f.append(f"no-orphans: {len(left)} process(es) outlived a killed caller: {left}")
        for p in started:                         # tidy any the platform does not guarantee
            if _alive(p):
                try:
                    os.kill(p, 9)
                except OSError:
                    pass
    for x in f:
        print("SELFTEST FAIL:", x)
    print(f"scoped_search selftest: {'FAIL' if f else 'ok'} ({len(f)} failure(s))")
    return 1 if f else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
