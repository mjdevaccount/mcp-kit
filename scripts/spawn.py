"""spawn -- the ONE way a repo's scripts start a child process: never with a visible console.

WHY (2026-12-05). A scheduled job started with DETACHED_PROCESS had NO console, so every console
program it spawned (git, once per worktree) got a NEW visible one: hundreds of terminal windows in
minutes. Any background script that shells out on Windows hits the same class.

THE RULE: a parent WITH a console passes nothing -- its children share that console,
inherit its stdio and get its Ctrl+C. A parent with NO console (detached, pythonw, a service) is the
one whose console children each open a new window, so only there does a spawn add CREATE_NO_WINDOW:
the child gets a HIDDEN console its own children share. That hidden console would also swallow the
child's stdio when the caller passed none, so the parent's own handles (DEVNULL where it has none)
are passed explicitly. DETACHED_PROCESS / CREATE_NEW_CONSOLE are always stripped: Windows ignores
CREATE_NO_WINDOW beside either, and a detached child is exactly the console-less parent above.

USE (the stdlib signatures, unchanged; creationflags you pass are kept):
    import spawn
    spawn.run(["git", "status"], capture_output=True, text=True, timeout=10)
    spawn.popen([...]); spawn.check_output([...]); spawn.call([...])
A console-less parent's popen() child holds the parent's own stdio when the caller passed none: a
long-lived child started that way keeps a launcher's pipe open until it exits. Pass stdout/stderr
(DEVNULL or a log) for a background child.

THE LINT is ruff's flake8-tidy-imports banned-api (TID251) in the CONSUMER's root ruff.toml:
subprocess.run/Popen/call/check_call/check_output/getoutput/getstatusoutput, os.system/os.popen/
os.spawn*/os.startfile, asyncio.create_subprocess_exec/shell and the two console-less flags. Files
that spawned before the ban are listed in that ruff.toml's per-file-ignores with their bare-spawn
count (`"scripts/x.py" = ["TID251"]  # 3`) -- a shrink-only list: a file is removed when it moves
here, never added.
  spawn.py --check --root <repo> [--against <base ref>]   holds that list: ruff runs ISOLATED with
      the root's banned-api and --ignore-noqa, so no nested config, extend-ignore or `# noqa` hides
      a hit; every count equals the file's live hits, and against the base no row is added and no
      count raised. 0 clean / 1 findings / 2 could not look.
  spawn.py --selftest [--root <repo> --tree scripts --tree ...]   the wrapper's own cases; with
      --root, also proves the consumer's lint FIRES on a bare spawn in each --tree (default
      scripts) and passes spawn.* (a root with no banned-api is a failure, not a skip).
"""
from __future__ import annotations

import functools
import json
import os
import pathlib
import re
import shutil
import subprocess  # noqa: TID251 -- this module IS the wrapper
import sys
from typing import Any

#: CREATE_NO_WINDOW (0 off Windows): a console-less parent's child gets a hidden console instead of a window
FLAG = getattr(subprocess, "CREATE_NO_WINDOW", 0) if sys.platform == "win32" else 0
#: DETACHED_PROCESS (0x8) and CREATE_NEW_CONSOLE (0x10): Windows IGNORES CREATE_NO_WINDOW beside either,
#: and a detached child's own console children each get a new visible window -- the 595-window storm
CONSOLELESS = 0x00000008 | 0x00000010
_STDIO = ("stdin", "stdout", "stderr")


def has_console() -> bool:
    """This process is attached to a console (visible or hidden). True off Windows (nothing to add)."""
    if sys.platform != "win32":
        return True
    import ctypes  # noqa: PLC0415
    buf = (ctypes.c_uint32 * 1)()
    return bool(ctypes.windll.kernel32.GetConsoleProcessList(buf, 1))


def _own(fd: int) -> int:
    """The parent's std handle `fd` if it is a real one, else DEVNULL."""
    try:
        os.fstat(fd)
        return fd
    except OSError:
        return subprocess.DEVNULL


def _kw(kw: dict[str, Any], flag: int = FLAG, console: bool | None = None,
        covered: tuple[str, ...] = ()) -> dict[str, Any]:
    """PURE given flag/console. The kwargs a spawn really gets (see THE RULE above)."""
    if not flag:
        return kw
    given = int(kw.get("creationflags") or 0)
    if console is None:
        console = has_console()
    if console:
        if given & CONSOLELESS:
            kw["creationflags"] = given & ~CONSOLELESS
        return kw
    kw["creationflags"] = (given & ~CONSOLELESS) | flag
    covered = set(covered)
    if kw.get("capture_output"):
        covered |= {"stdout", "stderr"}
    if "input" in kw:
        covered.add("stdin")
    for fd, k in enumerate(_STDIO):          # per stream: one left None would be the hidden console's
        if k not in covered and kw.get(k) is None:
            kw[k] = _own(fd)
    return kw


def run(*args: Any, **kw: Any) -> subprocess.CompletedProcess:
    return subprocess.run(*args, **_kw(kw))  # noqa: TID251, PLW1510 -- the wrapper; check= is the caller's


def popen(*args: Any, **kw: Any) -> subprocess.Popen:
    return subprocess.Popen(*args, **_kw(kw))  # noqa: TID251


def check_output(*args: Any, **kw: Any) -> Any:
    return subprocess.check_output(*args, **_kw(kw, covered=("stdout",)))  # noqa: TID251 -- it pipes stdout


def call(*args: Any, **kw: Any) -> int:
    return subprocess.call(*args, **_kw(kw))  # noqa: TID251


def _under(p: pathlib.Path, root: str | None) -> bool:
    if not root:
        return False
    try:
        return p.resolve().is_relative_to(pathlib.Path(root).resolve())
    except OSError:
        return True  # cannot tell = refuse it


def bash_near(exec_path: str | os.PathLike | None, levels: int = 3,
              system_root: str | None = None) -> str | None:
    """A file probe, no process. Git for Windows' bash.exe in a `bin/` above `git --exec-path`
    (`<Git>/mingw64/libexec/git-core` -> `<Git>/bin/bash.exe`: `levels` = 3 stops AT <Git>, never
    the folder above it), never one under %SystemRoot% (WSL's launcher lives there); else None."""
    if not exec_path:
        return None
    root = system_root if system_root is not None else os.environ.get("SystemRoot")
    for up in list(pathlib.Path(exec_path).parents)[:levels]:
        cand = up / "bin" / "bash.exe"
        if cand.is_file() and not _under(cand, root):
            return str(cand)
    return None


@functools.cache
def git_bash() -> str | None:
    """THE bash to run a POSIX script with, or None. On Windows: Git's own bash, found from
    `git --exec-path`, NEVER from PATH -- in plain PowerShell `bash` resolves to System32's WSL
    launcher, which reads C:/ paths on another filesystem (2026-12-05: a hook registrar refused
    the guard because its selftest took PATH's bash). Elsewhere: PATH's bash."""
    if os.name != "nt":
        return shutil.which("bash")
    try:
        ex = run(["git", "--exec-path"], capture_output=True, text=True, timeout=15).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return None
    return bash_near(ex)


#: one baseline row in ruff.toml: `"scripts/x.py" = ["TID251"]  # 3` (path, bare-spawn hits then)
_ROW = re.compile(r'^"([^"]+)"\s*=\s*\["TID251"\]\s*#\s*(\d+)\s*$', re.M)
#: this file's directory: the selftest's child processes import spawn from here
HERE = pathlib.Path(__file__).resolve().parent


def baseline(toml_text: str) -> dict[str, int]:
    """PURE. {path: hits} from ruff.toml's per-file-ignores rows (the count rides in the comment)."""
    return {m.group(1): int(m.group(2)) for m in _ROW.finditer(toml_text)}


def judge(now: dict[str, int], live: dict[str, int], then: dict[str, int] | None) -> list[str]:
    """PURE. Findings for the shrink-only baseline. `now` = this tree's rows, `live` = bare-spawn hits
    with the ignores switched off, `then` = the PR base's rows (None: the base has no baseline yet)."""
    f = [f"{p}: baselined at {n} but has {live.get(p, 0)} bare spawn(s) now -- set its count to "
         f"{live.get(p, 0)}" + (" (0: delete the row)" if not live.get(p, 0) else "")
         for p, n in sorted(now.items()) if live.get(p, 0) != n]
    f += [f"{p}: {n} bare spawn(s) and no baseline row -- use spawn.* (rows are never added)"
          for p, n in sorted(live.items()) if p not in now]
    if then is not None:
        f += [f"{p}: added to the baseline (base has no row) -- use spawn.* instead"
              for p in sorted(now) if p not in then]
        f += [f"{p}: baseline count raised {then[p]} -> {n} -- use spawn.* instead"
              for p, n in sorted(now.items()) if p in then and n > then[p]]
    return f


def _banned_config(toml_text: str) -> str:
    """The root ruff.toml's banned-api as ONE `--config` value, for an --isolated run."""
    import tomllib  # noqa: PLC0415
    banned = tomllib.loads(toml_text)["lint"]["flake8-tidy-imports"]["banned-api"]
    return ("lint.flake8-tidy-imports.banned-api = {"
            + ", ".join(f'{json.dumps(k)} = {{msg = "banned"}}' for k in sorted(banned)) + "}")


def live_hits(toml_text: str, root: pathlib.Path) -> dict[str, int]:
    """{repo-relative path: TID251 hits} with NOTHING able to hide one: ruff runs
    --isolated (no nested or root config, so no per-file-ignores, extend-per-file-ignores,
    extend-exclude or a nested ruff.toml that drops the ban) with the root's banned-api passed in,
    and --ignore-noqa (a `# noqa: TID251` is a hit to baseline, not a hiding place). Raises on a
    ruff that cannot judge; only TID251 rows count (a syntax error is not a spawn)."""
    r = run([sys.executable, "-m", "ruff", "check", ".", "--isolated", "--no-cache", "--ignore-noqa",
             "--select", "TID251", "--output-format", "json", "--config", _banned_config(toml_text)],
            capture_output=True, text=True, timeout=300, cwd=root)
    if r.returncode not in (0, 1):
        raise RuntimeError(f"ruff rc {r.returncode}: {r.stderr.strip()[:200]}")
    return count_rows(_ruff_rows(r.stdout, r.stderr), root)


def _ruff_rows(stdout: str, stderr: str = "") -> list[dict]:
    """PURE. ruff's JSON rows. ruff's json format ALWAYS prints a list (`[]` when clean), so empty
    or non-list output is a ruff that never judged -- `python -m ruff` with no ruff installed exits 1
    with empty stdout, which read as zero hits: a silent green once the baseline
    is empty. That raises (exit 2, could not look)."""
    try:
        rows = json.loads(stdout)
    except ValueError:
        rows = None
    if not isinstance(rows, list):
        raise RuntimeError(f"ruff printed no JSON list (not installed?): {(stderr or stdout).strip()[:200]}")
    return rows


def count_rows(rows: list[dict], root: pathlib.Path) -> dict[str, int]:
    """PURE. {repo-relative path: TID251 rows}; any other row (a syntax error) is not a spawn."""
    out: dict[str, int] = {}
    for row in rows:
        if row.get("code") != "TID251":
            continue
        p = pathlib.Path(row["filename"]).resolve().relative_to(root.resolve()).as_posix()
        out[p] = out.get(p, 0) + 1
    return out


def check(against: str | None, root: pathlib.Path) -> int:
    """0 clean, 1 findings, 2 could not look (ruff.toml, ruff or the base ref unreadable)."""
    try:
        text = (root / "ruff.toml").read_text(encoding="utf-8")
        live = live_hits(text, root)
    except (OSError, subprocess.SubprocessError, RuntimeError, ValueError, KeyError) as e:
        print(f"spawn baseline: COULD NOT LOOK -- {type(e).__name__}: {e}")
        return 2
    then = None
    if against:
        r = run(["git", "show", f"{against}:ruff.toml"], capture_output=True, text=True, timeout=60, cwd=root)
        if r.returncode == 0:
            then = baseline(r.stdout)
        elif run(["git", "rev-parse", "--verify", "--quiet", f"{against}^{{commit}}"],
                 capture_output=True, text=True, timeout=60, cwd=root).returncode != 0:
            print(f"spawn baseline: COULD NOT LOOK -- unknown ref {against!r}")
            return 2
    now = baseline(text)
    bad = judge(now, live, then)
    for b in bad:
        print("BASELINE:", b)
    print(f"spawn baseline: {'FINDINGS' if bad else 'OK'} -- {len(now)} baselined file(s), "
          f"{sum(now.values())} bare spawn(s) left; base {'had none' if then is None else len(then)}")
    return 1 if bad else 0


#: the child of the incident proof: do I have a console WINDOW at all? A CREATE_NO_WINDOW child has
#: hwnd 0. IsWindowVisible() is not the test: under Windows Terminal (the Windows 11 default) a
#: handed-off console's GetConsoleWindow() is ConPTY's hidden pseudo-window, so a child that DID get
#: a terminal window would still read "not visible".
_CHILD = "import ctypes; print('CHILD', int(bool(ctypes.windll.kernel32.GetConsoleWindow())))"
#: the console-less parent: spawns that child through spawn.run with NO stdio arguments
_PARENT = ("import sys; sys.path.insert(0, sys.argv[1]); import spawn; "
           "spawn.run([sys.executable, '-c', sys.argv[2]], timeout=60)")


def _flag_cases(f: list[str]) -> None:
    """THE RULE, on every platform (a win32-only test is a test CI never runs elsewhere)."""
    nw = 0x08000000
    for kw, flag, console, want, name in (
            ({}, nw, True, {}, "a parent WITH a console adds nothing (stdio, Ctrl+C shared)"),
            ({"creationflags": 0x8 | 0x200}, nw, True, {"creationflags": 0x200},
             "DETACHED_PROCESS is stripped even from a parent with a console"),
            ({"creationflags": 0x10}, nw, True, {"creationflags": 0}, "CREATE_NEW_CONSOLE is stripped"),
            ({}, nw, False, {"creationflags": nw, "stdin": "own", "stdout": "own", "stderr": "own"},
             "a console-less parent: the flag, and its OWN stdio (a hidden console would swallow it)"),
            ({"creationflags": 0x8 | 0x200, "capture_output": True}, nw, False,
             {"creationflags": 0x200 | nw, "capture_output": True, "stdin": "own"},
             "console-less + capture_output: flag kept beside the caller's, DETACHED stripped, stdin filled"),
            ({"input": "x", "stdout": -1}, nw, False, {"creationflags": nw, "input": "x", "stdout": -1, "stderr": "own"},
             "console-less + input=: stdin is the caller's, stderr filled"),
            ({"creationflags": 0x8}, 0, False, {"creationflags": 0x8}, "off Windows nothing changes")):
        got = _kw(dict(kw), flag, console)
        got = {k: ("own" if k in _STDIO and k not in kw else v) for k, v in got.items()}
        if got != want:
            f.append(f"_kw: {name} -- got {got}")
    if _kw({}, 0x08000000, False, covered=("stdout",)).get("stdout") is not None:
        f.append("_kw: check_output's stdout is its own pipe, never filled")
    if sys.platform != "win32" and not has_console():
        f.append("has_console(): off Windows there is nothing to add (True)")


def _incident(f: list[str]) -> None:
    """The incident condition, reproduced: a DETACHED (console-less) parent spawns a console program
    through spawn.run with no stdio. Its output must reach the parent's pipe and its console must not
    be a visible window. Windows only (the condition does not exist elsewhere)."""
    if sys.platform != "win32":
        return
    r = subprocess.run(  # noqa: TID251 -- the selftest STARTS the console-less parent on purpose
        # the BASE interpreter: a venv's python.exe is a launcher that, started detached, hands the
        # real interpreter a NEW visible console before our code runs (only the caller's flags help)
        [getattr(sys, "_base_executable", sys.executable), "-c", _PARENT, str(HERE), _CHILD],
        creationflags=0x00000008, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
    if "CHILD 0" not in r.stdout:
        f.append(f"a console-less parent's child must print to the parent and open NO visible window: "
                 f"rc {r.returncode} out {r.stdout.strip()[:80]!r} err {r.stderr.strip()[-160:]!r}")


def _git_bash_cases(f: list[str]) -> None:
    """git_bash() both ways: found from a git tree, refused where the tree has none; and on Windows
    it still finds Git's bash from a PLAIN POWERSHELL PATH (Git/cmd + System32 only: no bash but
    WSL's on it). Run by CI's Windows job (powershell-lint), not only on the workstation."""
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        ex = pathlib.Path(d) / "Git" / "mingw64" / "libexec" / "git-core"
        ex.mkdir(parents=True)
        if bash_near(ex) is not None:
            f.append("bash_near: a git tree with no bin/bash.exe must give None")
        (pathlib.Path(d) / "Git" / "bin").mkdir()
        (pathlib.Path(d) / "Git" / "bin" / "bash.exe").write_bytes(b"")
        if bash_near(ex) != str(pathlib.Path(d) / "Git" / "bin" / "bash.exe"):
            f.append(f"bash_near: <Git>/bin/bash.exe three levels above the exec-path: {bash_near(ex)}")
        if bash_near(None) is not None or bash_near("") is not None:
            f.append("bash_near: no exec-path gives None")
        # the folder ABOVE <Git> is not Git's: a stray <above>/bin/bash.exe is never taken
        (pathlib.Path(d) / "Git" / "bin" / "bash.exe").unlink()
        (pathlib.Path(d) / "bin").mkdir()
        (pathlib.Path(d) / "bin" / "bash.exe").write_bytes(b"")
        if bash_near(ex) is not None:
            f.append(f"bash_near: a bash.exe above <Git> is not Git's: {bash_near(ex)}")
        # under %SystemRoot% is never Git's (a pretend SystemRoot, so the case runs anywhere)
        win = pathlib.Path(d) / "Win"
        wex = win / "Git" / "mingw64" / "libexec" / "git-core"
        wex.mkdir(parents=True)
        (win / "Git" / "bin").mkdir()
        (win / "Git" / "bin" / "bash.exe").write_bytes(b"")
        if bash_near(wex, system_root=str(win)) is not None:
            f.append(f"bash_near: a bash.exe under SystemRoot is never Git's: {bash_near(wex, system_root=str(win))}")
        if bash_near(wex, system_root="") is None:
            f.append("bash_near: outside SystemRoot the same tree is Git's")
    if os.name != "nt":
        if not git_bash():
            f.append("git_bash: no bash on PATH off Windows")
        return
    sh = git_bash()
    sysroot = os.environ.get("SystemRoot", r"C:\Windows")
    if not sh or _under(pathlib.Path(sh), sysroot) or not sh.lower().endswith("bash.exe"):
        f.append(f"git_bash: Git's bash.exe, never one under SystemRoot: {sh!r}")
        return
    # plain PowerShell's PATH: Git/cmd (git.exe, NO bash.exe) + System32 (WSL's bash.exe). On that
    # PATH a PATH lookup finds WSL's bash or none -- never `sh` -- so the case can tell them apart.
    cmd = pathlib.Path(sh).parents[1] / "cmd"
    plain = os.pathsep.join((str(cmd), os.path.join(sysroot, "System32")))
    if not (cmd / "git.exe").is_file() or shutil.which("bash", path=plain) == sh:
        f.append(f"git_bash: cannot build a plain-PowerShell PATH from {cmd} (no git.exe, or a bash on it)")
        return
    r = run([sys.executable, "-c", f"import sys; sys.path.insert(0, {str(HERE)!r}); "
             "import spawn; print(spawn.git_bash())"],
            env={**os.environ, "PATH": plain}, capture_output=True, text=True, timeout=60)
    if r.stdout.strip() != sh:
        f.append(f"git_bash from a plain-PowerShell PATH ({plain}) found {r.stdout.strip()!r}, "
                 f"want {sh!r}: {r.stderr.strip()[-160:]}")


def selftest(root: pathlib.Path | None = None, trees: tuple[str, ...] = ("scripts",)) -> list[str]:
    f: list[str] = []
    _git_bash_cases(f)
    # the ratchet, both directions (pure)
    rows = '"a.py" = ["TID251"]  # 2\n"b.py" = ["TID251"]  # 1\n'
    if baseline(rows) != {"a.py": 2, "b.py": 1}:
        f.append(f"baseline() misread its rows: {baseline(rows)}")
    for now, live, then, want, name in (
            ({"a.py": 2}, {"a.py": 2}, {"a.py": 2}, 0, "an unchanged baseline is clean"),
            ({"a.py": 1}, {"a.py": 1}, {"a.py": 2}, 0, "a lowered count is clean"),
            ({"a.py": 2}, {"a.py": 2}, None, 0, "no base baseline yet is clean"),
            ({"a.py": 2}, {"a.py": 3}, {"a.py": 2}, 1, "a baselined file that grew is red"),
            ({"a.py": 2}, {"a.py": 1}, {"a.py": 2}, 1, "a count left above live is red (ratchet down)"),
            ({"a.py": 2}, {}, {"a.py": 2}, 1, "a row for a file with no bare spawn left is red"),
            ({"a.py": 2}, {"a.py": 2, "c.py": 1}, {"a.py": 2}, 1, "a bare spawn with no row is red"),
            ({"a.py": 2, "c.py": 1}, {"a.py": 2, "c.py": 1}, {"a.py": 2}, 1, "a row added vs base is red"),
            ({"a.py": 3}, {"a.py": 3}, {"a.py": 2}, 1, "a count raised vs base is red")):
        got = judge(now, live, then)
        if len(got) != want:
            f.append(f"judge(): {name} -- got {got}")
    cfg = _banned_config('[lint.flake8-tidy-imports.banned-api]\n"os.system".msg = "x"\n"subprocess.run".msg = "y"\n')
    if '"os.system" = {msg' not in cfg or '"subprocess.run" = {msg' not in cfg:
        f.append(f"_banned_config() must carry every banned name: {cfg}")
    rows = [{"code": "TID251", "filename": str(HERE / "x.py")},
            {"code": None, "filename": str(HERE / "x.py")}]
    if count_rows(rows, HERE.parent) != {f"{HERE.name}/x.py": 1}:
        f.append(f"count_rows(): only TID251 rows count (a syntax error is not a spawn): {count_rows(rows, HERE.parent)}")
    for out, ok in (("[]", True), ('[{"code": "TID251"}]', True), ("", False), ("{}", False), ("nope", False)):
        try:
            _ruff_rows(out)
            got = True
        except RuntimeError:
            got = False
        if got is not ok:
            f.append(f"_ruff_rows({out!r}): {'a JSON list is read' if ok else 'no JSON list = could not look (2)'}")
    _flag_cases(f)
    _incident(f)
    r = run([sys.executable, "-c", "print('ok')"], capture_output=True, text=True, timeout=60)
    if r.returncode != 0 or r.stdout.strip() != "ok":
        f.append(f"run() must behave as subprocess.run: rc {r.returncode} {r.stdout!r}")
    if root is None:
        return f
    # the consumer's lint must FIRE on a bare spawn in every covered tree, and pass the wrapper
    try:
        _banned_config((root / "ruff.toml").read_text(encoding="utf-8"))
    except (OSError, ValueError, KeyError) as e:
        f.append(f"--root {root}: no ruff.toml banned-api to prove ({type(e).__name__}: {e})")
        return f
    for where in trees:
        for body, want_hit, name in (
                ("import subprocess\nsubprocess.run(['git', 'status'])\n", True, "subprocess.run"),
                ("from subprocess import Popen\nPopen(['git'])\n", True, "from subprocess import Popen"),
                ("import os\nos.system('git status')\n", True, "os.system"),
                ("import subprocess\nf = subprocess.DETACHED_PROCESS\n", True, "subprocess.DETACHED_PROCESS"),
                ("import subprocess\nsubprocess.check_output(['git'])\n", True, "subprocess.check_output"),
                ("import subprocess\nsubprocess.call(['git'])\n", True, "subprocess.call"),
                ("import asyncio\nasyncio.create_subprocess_exec('git')\n", True, "asyncio.create_subprocess_exec"),
                ("import os\nos.spawnv(os.P_WAIT, 'git', ['git'])\n", True, "os.spawnv"),
                ("import spawn\nspawn.run(['git', 'status'])\n", False, "spawn.run")):
            try:
                r = run([sys.executable, "-m", "ruff", "check", "--no-cache", "--output-format", "concise",
                         "--stdin-filename", str(root / where / "_spawn_lint_probe.py"), "-"],
                        input=body, capture_output=True, text=True, timeout=120, cwd=root)
            except (OSError, subprocess.SubprocessError) as e:
                f.append(f"ruff could not run ({type(e).__name__}): the lint is unproven")
                return f
            if r.returncode not in (0, 1):
                f.append(f"ruff could not judge the probe (rc {r.returncode}): {r.stderr.strip()[:160]}")
                return f
            if ("TID251" in r.stdout) != want_hit:
                f.append(f"the TID251 lint {'missed' if want_hit else 'flagged'} {name} in {where}/: "
                         f"{r.stdout.strip()[:160]}")
    return f


def _main(argv: list[str]) -> int:
    import argparse  # noqa: PLC0415
    ap = argparse.ArgumentParser(description="spawn.py: the console-safe spawn wrapper and its lint")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--selftest", action="store_true")
    # ONLY the Git Bash finder's cases: a Windows CI job without ruff runs it
    mode.add_argument("--selftest-git-bash", action="store_true")
    mode.add_argument("--check", action="store_true")
    ap.add_argument("--root", type=pathlib.Path, default=None,
                    help="the consumer repo (its ruff.toml); --check defaults to the current directory")
    ap.add_argument("--tree", action="append", default=None, help="a tree the lint covers (repeat)")
    ap.add_argument("--against", default=None, help="--check: the base ref the list may not grow from")
    a = ap.parse_args(argv)
    if a.selftest or a.selftest_git_bash:
        bad: list[str] = []
        if a.selftest_git_bash:
            _git_bash_cases(bad)
        else:
            bad = selftest(a.root.resolve() if a.root else None, tuple(a.tree or ("scripts",)))
        for b in bad:
            print("SELFTEST FAIL:", b)
        print("spawn selftest:", "FAIL" if bad else "OK", "" if a.root or a.selftest_git_bash else "(no --root: the lint cases were not run)")
        return 1 if bad else 0
    if a.check:
        return check(a.against, (a.root or pathlib.Path.cwd()).resolve())
    print(__doc__)
    return 0


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
