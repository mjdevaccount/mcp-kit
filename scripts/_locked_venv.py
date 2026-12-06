"""_locked_venv -- an entry script that needs its LOCKED venv runs under it even when called as bare `python`.

WHY. A consumer's tools import a dependency that only its locked venv (`uv sync --locked --project
<dir>`) carries, while its docs and NEXT lines say `python <script>`; on a shared interpreter that call
dies with ModuleNotFoundError. A scheduled task already runs the venv (_pyshim.ps1); this is the same
rule for an interactive call, in Python, before the first third-party import:

  the module imports            nothing happens (CI, the venv itself, an activated shell)
  it does not, the venv exists  the SAME argv runs under the venv's python; its exit code is
                                this process's (0 / 1 finding / 2 could not look, unchanged)
  the venv is missing, or the   exit 2 naming the fix (`uv sync --locked --project <venv's parent>`)
  venv itself lacks it          -- never a fall back to unlocked code, never a loop (_LOCKED_VENV_HOP)

The VENV IS THE CALLER'S, passed by path (`require("pkg", venv=<its project>/.venv)`): this file sits
in the kit, whose own directory holds no venv.

A subprocess (spawn.call), not os.execv: on Windows execv returns to the caller at once, so the exit code and
the wait would be lost.

Usage: _locked_venv.py --selftest
"""
from __future__ import annotations

import importlib.util
import os
import pathlib
import sys
from collections.abc import Callable, Sequence

HOP = "_LOCKED_VENV_HOP"


def fix(venv: pathlib.Path) -> str:
    return f"uv sync --locked --project {venv.parent}"


def interpreter(venv: pathlib.Path) -> pathlib.Path | None:
    for rel in ("Scripts/python.exe", "bin/python"):
        p = venv / rel
        if p.is_file():
            return p
    return None


def ensure(module: str, *, venv: pathlib.Path, argv: Sequence[str] | None = None,
           found: Callable[[str], bool] = lambda m: importlib.util.find_spec(m) is not None,
           run: Callable[..., int] | None = None,
           env: dict[str, str] | None = None) -> int | None:
    """None when `module` imports here; else the exit code the caller must exit with."""
    if found(module):
        return None
    env = dict(os.environ if env is None else env)
    py = interpreter(venv)
    if py is None or env.get(HOP):
        why = "its venv lacks it too" if env.get(HOP) else f"{venv} does not exist"
        print(f"{module} is not importable here and {why}: run `{fix(venv)}`", file=sys.stderr)
        return 2
    env[HOP] = "1"
    if run is None:
        import spawn  # this kit's subprocess wrapper, beside this file (CREATE_NO_WINDOW only when consoleless)

        run = spawn.call
    # orig_argv keeps the interpreter's own flags (-u, -X utf8); sys.argv drops them (review 2026-12-06)
    return run([str(py), *(sys.orig_argv[1:] if argv is None else argv)], env=env)


def require(module: str, *, venv: pathlib.Path) -> None:
    """Call at the top of an entry script, before its first third-party import."""
    code = ensure(module, venv=venv)
    if code is not None:
        sys.exit(code)


def selftest() -> int:
    import contextlib
    import io
    import tempfile

    fails: list[str] = []

    def check(label: str, ok: bool) -> None:
        print(f"  {'ok  ' if ok else 'FAIL'} {label}")
        if not ok:
            fails.append(label)

    with tempfile.TemporaryDirectory() as td:
        venv = pathlib.Path(td) / "proj" / ".venv"
        ran: list[tuple[list[str], dict]] = []

        def run_(cmd: list[str], env: dict) -> int:
            ran.append((cmd, env))
            return 1

        check("an importable module re-runs nothing",
              ensure("x", argv=["a.py"], venv=venv, found=lambda m: True, run=run_, env={}) is None and not ran)
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            code = ensure("x", argv=["a.py"], venv=venv, found=lambda m: False, run=run_, env={})
        check("no venv is exit 2 naming the uv sync fix for THAT venv's project, never unlocked code",
              code == 2 and fix(venv) in err.getvalue() and str(venv.parent) in err.getvalue() and not ran)
        (venv / "Scripts").mkdir(parents=True)
        (venv / "Scripts" / "python.exe").write_text("")
        code = ensure("x", argv=["a.py", "why", "r#1"], venv=venv, found=lambda m: False, run=run_, env={})
        check("a missing module re-runs the SAME argv under the venv, its exit code passed back",
              code == 1 and ran[0][0] == [str(venv / "Scripts" / "python.exe"), "a.py", "why", "r#1"]
              and ran[0][1].get(HOP) == "1")
        with contextlib.redirect_stderr(io.StringIO()):
            code = ensure("x", argv=["a.py"], venv=venv, found=lambda m: False, run=run_, env={HOP: "1"})
        check("a venv that lacks it too is exit 2, never a loop", code == 2 and len(ran) == 1)
        with contextlib.redirect_stderr(io.StringIO()):
            try:
                require("x" * 3 + "_never_importable", venv=pathlib.Path(td) / "none")
                check("require exits when the module is missing", False)
            except SystemExit as e:
                check("require exits 2 when neither here nor the venv has it", e.code == 2)
    print(f"locked-venv: selftest {'FAILED' if fails else 'OK'} ({len(fails)} failing)")
    return 1 if fails else 0


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        raise SystemExit(selftest())
    print(__doc__)
    raise SystemExit(2)
