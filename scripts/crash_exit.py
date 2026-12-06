"""A crashed detector is COULD NOT LOOK: exit 2 -- never 1 ("looked, found findings"), never 0.

Python ends an uncaught exception with exit 1, which a detector whose exit 1 means "findings"
(or "not ready") would report as a verdict it never reached. `install()` replaces sys.excepthook
so ANY uncaught exception -- a failed sibling import at load time and KeyboardInterrupt included
-- prints one line to stderr (script name, type + message, no traceback) and exits 2.
SystemExit never reaches an excepthook, so an explicit exit code passes through untouched.

Stdlib only. Install it BEFORE the entry script's first import that can fail. Either import it
once this scripts/ directory is on sys.path, or load it BY PATH when it may not be (under
`python -I` the script's own directory is not on sys.path, which is the very failure this must
report):

    runpy.run_path(str(<kit scripts dir> / "crash_exit.py"))["install"]()

`python crash_exit.py --selftest` proves the exit-2 contract in a child process.
"""
import os
import sys


def _hook(kind, exc, tb) -> None:
    try:
        sys.stdout.flush()
        msg = " ".join(str(exc).split())[:300]
        sys.stderr.write(f"{os.path.basename(sys.argv[0])}: COULD NOT LOOK: CRASHED {kind.__name__}{': ' * bool(msg)}{msg}\n")
        sys.stderr.flush()
    except BaseException:  # noqa: BLE001, S110 - nothing left to print with; the exit code still says it
        pass
    os._exit(2)  # an excepthook cannot set the exit code any other way (sys.exit here is reported, then 1)


def install() -> None:
    sys.excepthook = _hook


def _selftest() -> int:
    """Each shape in a child process: a crash and a failed import exit 2 with one line; an
    explicit exit code and a clean run pass through; without install() a crash is Python's 1."""
    import pathlib  # noqa: PLC0415
    import subprocess  # noqa: PLC0415
    here = str(pathlib.Path(__file__).resolve())
    pre = f"import runpy; runpy.run_path({here!r})['install'](); "
    cases = [
        ("a raise exits 2", pre + "raise ValueError('boom\\n  two lines')", 2, "COULD NOT LOOK: CRASHED ValueError: boom two lines"),
        ("a failed import exits 2", pre + "import no_such_module_anywhere_kit", 2, "CRASHED ModuleNotFoundError"),
        ("an empty message names the type alone", pre + "raise KeyError", 2, "CRASHED KeyError\n"),
        ("an explicit exit code passes through", pre + "raise SystemExit(1)", 1, None),
        ("a clean run exits 0", pre + "print('ok')", 0, None),
        ("without install() a crash is Python's 1 (the hook is what changes it)", "raise ValueError('x')", 1, None),
    ]
    fails = []
    for name, code, want_rc, want_err in cases:
        p = subprocess.run([sys.executable, "-I", "-c", code], capture_output=True, text=True, timeout=60, check=False)
        if p.returncode != want_rc:
            fails.append(f"{name}: rc={p.returncode}, want {want_rc} (stderr: {p.stderr.strip()[:200]})")
        elif want_err is not None and want_err not in p.stderr:
            fails.append(f"{name}: stderr lacks [{want_err!r}]: {p.stderr!r}")
        elif want_rc == 2 and "Traceback" in p.stderr:
            fails.append(f"{name}: a traceback was printed")
    for f in fails:
        print(f"crash_exit selftest FAIL: {f}", file=sys.stderr)
    if fails:
        return 1
    print(f"crash_exit: selftest OK ({len(cases)} shapes: raise, failed import, bare type -> 2 with one line; "
          "SystemExit and a clean run pass through; un-hooked crash is 1)")
    return 0


if __name__ == "__main__":
    if sys.argv[1:] == ["--selftest"]:
        raise SystemExit(_selftest())
    print("usage: crash_exit.py --selftest (import it, or load it by path, and call install())", file=sys.stderr)
    raise SystemExit(2)
