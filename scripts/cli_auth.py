#!/usr/bin/env python3
"""Is the workstation's `claude` CLI still signed in? Read from the credentials file, never asked.

WHY, 2026-10-18. The terminal CLI (the native install at ~/.local/bin/claude.exe) had been LOGGED
OUT for an unknown stretch -- `claude auth status` said loggedIn false -- and nothing said so. It
surfaced only because a handoff note happened to carry "operator owes: claude CLI /login". The
desktop app's own sessions authenticate separately, so every Code-tab session kept working and
the dead CLI looked exactly like a healthy one nobody was using.

The signal is `claudeAiOauth.refreshTokenExpiresAt` in ~/.claude/.credentials.json: the access
token expires every few hours and refreshes itself; the REFRESH token is what ends a login. This
reads key PRESENCE and the two expiry integers only -- never a token value, never printed, never
passed anywhere. No subprocess: `claude auth status` costs ~2.3s, which is too much for a check
that runs at every session start.

Healthy prints NOTHING (a permanent green line trains the reader to skip the brief). A file that
cannot be read prints ONE line saying the state is UNKNOWN -- a checker that cannot look must not
claim the login is fine. A machine with no native CLI installed prints nothing: there is no CLI
to be logged out of.

Usage: cli_auth.py            print the brief lines (exit 0 clean / 1 findings / 2 could not look)
       cli_auth.py --selftest
"""
from __future__ import annotations

import datetime as dt
import json
import os
import pathlib
import sys

CONFIG_DIR = pathlib.Path(os.environ.get("CLAUDE_CONFIG_DIR") or pathlib.Path.home() / ".claude")
CREDS = CONFIG_DIR / ".credentials.json"
CLI = pathlib.Path.home() / ".local" / "bin" / "claude.exe"
WARN_DAYS = 7
LOGIN = "`claude auth login` in a terminal (browser sign-in)"


def probe() -> tuple[dict | None, str]:
    """(the claudeAiOauth expiry facts, why-unreadable). Values are reduced to ints/booleans here,
    so nothing secret leaves this function."""
    if not CREDS.exists():
        return ({"present": False}, "")
    try:
        oauth = json.loads(CREDS.read_text(encoding="utf-8")).get("claudeAiOauth")
    except Exception as exc:                                    # noqa: BLE001
        return (None, f"{type(exc).__name__}")
    if not isinstance(oauth, dict):
        return ({"present": False}, "")
    return ({"present": True, "refresh_expires_ms": oauth.get("refreshTokenExpiresAt")}, "")


def render(facts: dict | None, now: dt.datetime, why: str = "") -> list[str]:
    if facts is None:
        return [f"CLI-AUTH: {CREDS.name} unreadable ({why}) - claude CLI login state UNKNOWN"]
    if not facts.get("present"):
        return [f"CLI-AUTH: the claude CLI is LOGGED OUT (no claude.ai login in {CREDS.name}) - "
                f"{LOGIN}"]
    ms = facts.get("refresh_expires_ms")
    if not isinstance(ms, int):
        return ["CLI-AUTH: no refreshTokenExpiresAt in the CLI login - expiry UNKNOWN (format "
                "changed?); `claude auth status` says whether it is signed in"]
    exp = dt.datetime.fromtimestamp(ms / 1000, dt.timezone.utc)
    left = exp - now
    if left.total_seconds() <= 0:
        return [f"CLI-AUTH: the claude CLI login EXPIRED {exp:%Y-%m-%d} (refresh token) - {LOGIN}"]
    if left < dt.timedelta(days=WARN_DAYS):
        return [f"CLI-AUTH: the claude CLI login expires in {left.days}d ({exp:%Y-%m-%d %H:%MZ}) - "
                f"{LOGIN} before then"]
    return []


def lines(now: dt.datetime | None = None) -> list[str]:
    if not CLI.exists():
        return []
    facts, why = probe()
    return render(facts, now or dt.datetime.now(dt.timezone.utc), why)


def selftest() -> list[str]:
    f: list[str] = []
    now = dt.datetime(2026, 10, 18, 19, 0, tzinfo=dt.timezone.utc)
    ms = lambda d: int((now + d).timestamp() * 1000)            # noqa: E731
    if render({"present": True, "refresh_expires_ms": ms(dt.timedelta(days=27))}, now):
        f.append("a login with 27 days left printed a line -- permanent green trains skipping")
    out = render({"present": False}, now)
    if len(out) != 1 or "LOGGED OUT" not in out[0] or "auth login" not in out[0]:
        f.append(f"a missing login was not called LOGGED OUT with the fix: {out}")
    out = render({"present": True, "refresh_expires_ms": ms(dt.timedelta(days=-1))}, now)
    if len(out) != 1 or "EXPIRED" not in out[0]:
        f.append(f"an expired refresh token was not called EXPIRED: {out}")
    out = render({"present": True, "refresh_expires_ms": ms(dt.timedelta(days=3, hours=2))}, now)
    if len(out) != 1 or "expires in 3d" not in out[0]:
        f.append(f"a login 3 days from expiry did not warn with the count: {out}")
    if not any("UNKNOWN" in x for x in render({"present": True, "refresh_expires_ms": None}, now)):
        f.append("a login with no expiry field read as healthy -- unknown is not fine")
    out = render(None, now, "JSONDecodeError")
    if len(out) != 1 or "UNKNOWN" not in out[0]:
        f.append(f"an unreadable credentials file did not say UNKNOWN: {out}")
    # The line must never carry a token: render() only ever sees ints and booleans.
    if any("Token\"" in x or "sk-ant" in x for x in render({"present": False}, now)):
        f.append("a CLI-AUTH line carried credential material")
    return f


def main(argv: list[str]) -> int:
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:                                           # noqa: BLE001
        pass
    if "--selftest" in argv:
        fails = selftest()
        for x in fails:
            print(f"  SELFTEST FAIL: {x}")
        print(f"cli-auth: selftest {'FAILED' if fails else 'OK'}")
        return 1 if fails else 0
    if not CLI.exists():
        print(f"cli-auth: no native CLI at {CLI} - nothing to check")
        return 2
    facts, why = probe()
    got = render(facts, dt.datetime.now(dt.timezone.utc), why)
    for x in got:
        print(x)
    if facts is None:
        return 2
    return 1 if got else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
