#!/usr/bin/env python3
"""session_plumbing -- the processes a session CLI starts for ITSELF: MCP servers and hooks.

WHY (2026-11-12). `slice_seed.py preflight` refused a clear twice with
`WAIT pid ... [n procs, via session]` + OWNED for four trees: tavily-mcp, server-github, the
Mcp.Gateway and a running slice_gate.py Stop hook. inflight.live_by_root keys a tree on the
ancestor that is a DIRECT child of a session CLI and took every such tree for a Bash tool call --
but an MCP server is a direct child of the CLI too, alive as long as the session is, so the
skill's "let it finish" never comes true. A guard that refuses for the wrong reason parks a child
forever. The app itself (`clear_session`) saw no live work.

WHAT IS PLUMBING. A tree whose key process's command line carries a command the Claude configs
DECLARE -- the same files the CLI reads to start them:
    ~/.claude.json                    mcpServers (top level and per project)
    %APPDATA%/Claude/claude_desktop_config.json   mcpServers
    ~/.claude/settings.json, settings.local.json  hooks
    ~/.claude/plugins/**/hooks/hooks.json, .mcp.json  (${CLAUDE_PLUGIN_ROOT} resolved)
Declared, not guessed from a name: a process called `npx` is work as often as it is a server.

BOTH DIRECTIONS. The Bash tool's own shell sources `.claude/shell-snapshots/snapshot-*` (read off a
live CLI, 2026-11-20); a tree with that marker is ALWAYS work, even when its command names a hook
script (`python hooks/slice_gate.py --selftest` is a test run, not the Stop hook). A config that
cannot be read yields no signatures, so its servers count as work again: unknown never hides a tree.
Plumbing is REPORTED (preflight prints a NOTE), never dropped.

    signatures(home=None, appdata=None) -> [(kind, name, sig)]
    match(cmdline, sigs) -> (kind, name) | None
    split(procs) -> (work, plumbing)   over live_by_root's (pid, label) rows
    session_plumbing.py --selftest
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import sys
import tempfile

#: The Bash tool's shell: `bash -c source .../.claude/shell-snapshots/snapshot-bash-<n>.sh ...`.
BASH_TOOL_MARK = "/.claude/shell-snapshots/"
#: What live_by_root appends to a plumbing tree's label; split() reads it back.
TAG = ", session plumbing: "
_MIN_SIG = 6          # shorter than this ("-y", "mcp") would match half the process table


def _norm(s: str) -> str:
    """cmd.exe escapes args with ^ (`npx ^-y^ ^tavily-mcp^`), quoting varies, and so do slashes."""
    s = s.replace("^", "").replace('"', "").replace("'", "").replace("\\", "/").lower()
    return re.sub(r"\s+", " ", s).strip()


def _sig(command: str, args=(), plugin_root: str = "") -> str:
    """The one distinctive piece of a declared command: its longest path-like token (a script, a
    dll, a package@version), else its last word, else the whole line. Too short to be distinctive
    = no signature, so the process counts as work (unknown never hides a tree)."""
    line = " ".join([str(command), *(str(a) for a in args or ())])
    if plugin_root:
        line = line.replace("${CLAUDE_PLUGIN_ROOT}", plugin_root)
    norm = _norm(line)
    toks = norm.split(" ")
    paths = [t for t in toks if "/" in t and len(t) >= _MIN_SIG]
    for cand in (max(paths, key=len) if paths else "", toks[-1], norm):
        if len(cand) >= _MIN_SIG:
            return cand
    return ""


def _load(p: pathlib.Path) -> dict:
    try:
        d = json.loads(p.read_text(encoding="utf-8"))
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def _servers(d: dict, src: str, plugin_root: str = "") -> list[tuple[str, str, str]]:
    blocks = [d.get("mcpServers") or {}]
    blocks += [(v or {}).get("mcpServers") or {} for v in (d.get("projects") or {}).values()
               if isinstance(v, dict)]
    return [("mcp", f"{name} ({src})", _sig(e["command"], e.get("args") or (), plugin_root))
            for b in blocks if isinstance(b, dict)
            for name, e in b.items() if isinstance(e, dict) and e.get("command")]   # http: no process


def _hooks(d: dict, src: str, plugin_root: str = "") -> list[tuple[str, str, str]]:
    out = []
    for event, groups in (d.get("hooks") or {}).items():
        for g in groups if isinstance(groups, list) else []:
            for h in (g or {}).get("hooks") or []:
                if isinstance(h, dict) and h.get("command"):
                    out.append(("hook", f"{event} ({src})",
                                _sig(h["command"], h.get("args") or (), plugin_root)))
    return out


def signatures(home: str | None = None, appdata: str | None = None) -> list[tuple[str, str, str]]:
    h = pathlib.Path(home or os.path.expanduser("~"))
    ad = pathlib.Path(appdata or os.environ.get("APPDATA") or h / "AppData" / "Roaming")
    sigs = _servers(_load(h / ".claude.json"), "~/.claude.json")
    sigs += _servers(_load(ad / "Claude" / "claude_desktop_config.json"), "desktop config")
    for name in ("settings.json", "settings.local.json"):
        sigs += _hooks(_load(h / ".claude" / name), name)
    plugins = h / ".claude" / "plugins"
    for depth in range(1, 5):                      # <kind>/<id>/<plugin>/hooks/hooks.json and kin
        stem = "/".join(["*"] * depth)
        for hj in plugins.glob(f"{stem}/hooks/hooks.json"):
            root = str(hj.parent.parent)
            sigs += _hooks(_load(hj), f"plugin {hj.parent.parent.name}", root)
        for mj in plugins.glob(f"{stem}/.mcp.json"):
            sigs += _servers(_load(mj), f"plugin {mj.parent.name}", str(mj.parent))
    return [s for s in sigs if s[2]]


def match(cmdline: str, sigs) -> tuple[str, str] | None:
    c = _norm(cmdline)
    if not c or BASH_TOOL_MARK in c:
        return None
    return next(((k, n) for k, n, s in sigs if re.search(r"(?:^|[\s=])" + re.escape(s) + r"(?=\s|$)", c)),
                None)


def split(procs):
    """live_by_root rows -> (work, plumbing). Plumbing rows carry TAG in their label."""
    return [p for p in procs if TAG not in p[1]], [p for p in procs if TAG in p[1]]


def selftest() -> int:
    fails: list[str] = []
    with tempfile.TemporaryDirectory() as td:
        home, appdata = pathlib.Path(td) / "home", pathlib.Path(td) / "appdata"
        (home / ".claude").mkdir(parents=True)
        (appdata / "Claude").mkdir(parents=True)
        (home / ".claude.json").write_text(json.dumps({
            "mcpServers": {
                "tavily": {"command": "cmd", "args": ["/c", "npx", "-y", "tavily-mcp"]},
                "github": {"command": "powershell", "args": ["-NoProfile", "-Command",
                           "$env:T = (gh auth token); npx -y @modelcontextprotocol/server-github@2025.4.8"]},
                "remote": {"type": "http", "url": "https://example.invalid/mcp"},
                "short": {"command": "uvx", "args": ["mcp"]}},
            "projects": {"C:/x": {"mcpServers": {"gw": {"command": "dotnet",
                                                        "args": ["C:/r/mcp/Gateway/bin/live/1/Mcp.Gateway.dll"]}}}}}))
        (home / ".claude" / "settings.json").write_text(json.dumps({"hooks": {"Stop": [{"hooks": [
            {"type": "command", "command": 'python "C:\\r\\mcp\\hooks\\slice_gate.py"'}]}]}}))
        pr = home / ".claude" / "plugins" / "synced" / "abc" / "estate-core"
        (pr / "hooks").mkdir(parents=True)
        (pr / "hooks" / "hooks.json").write_text(json.dumps({"hooks": {"PreToolUse": [{"hooks": [
            {"type": "command", "command": "python", "args": ["${CLAUDE_PLUGIN_ROOT}/hooks/clear_gate.py"]}]}]}}))
        (appdata / "Claude" / "claude_desktop_config.json").write_text("{not json")   # unreadable
        sigs = signatures(str(home), str(appdata))
        cases = [  # (label, live command line, want kind or None)
            ("tavily via cmd carets", r"C:\WINDOWS\system32\cmd.exe /d /s /c npx ^-y^ ^tavily-mcp^", "mcp"),
            ("server-github", "powershell -NoProfile -Command $env:T = (gh auth token); "
                              "npx -y @modelcontextprotocol/server-github@2025.4.8", "mcp"),
            ("gateway, other slashes", r"dotnet C:\r\mcp\Gateway\bin\live\1\Mcp.Gateway.dll", "mcp"),
            ("the Stop hook", r'C:\Program Files\Git\bin\bash.exe -c python "C:\r\mcp\hooks\slice_gate.py"', "hook"),
            ("a plugin hook", f"python {pr}/hooks/clear_gate.py", "hook"),
            ("a Bash-tool pytest", "C:/Program Files/Git/bin/bash.exe -c source "
                                   "/c/Users/m/.claude/shell-snapshots/snapshot-bash-1.sh && uv run pytest", None),
            ("Bash tool running a hook's selftest", "bash.exe -c source /c/Users/m/.claude/shell-snapshots/"
                                                    r'snapshot-bash-1.sh && python C:\r\mcp\hooks\slice_gate.py --selftest', None),
            ("a bare npx that no config declares", "cmd.exe /c npx -y some-other-tool", None),
            ("a declared name as a PREFIX is not the server", "cmd.exe /c npx -y tavily-mcp-fork", None),
            ("a pytest whose venv python shares the hook's interpreter", r"C:\w\.venv\Scripts\python.exe "
                                                                         "pytest.exe -q tests/test_x.py", None),
            ("a too-short server arg matches nothing on its own", "uvx mcp-run-something", None),
            ("empty command line", "", None),
        ]
        for label, cmd, want in cases:
            got = match(cmd, sigs)
            if (got[0] if got else None) != want:
                fails.append(f"{label}: want {want}, got {got}")
        if any("remote" in n for _, n, _ in sigs):
            fails.append("an http server has no process and must yield no signature")
        if signatures(str(pathlib.Path(td) / "nobody"), str(appdata)):
            fails.append("no readable config must mean NO signatures (count as work), not a guess")
        work, plumb = split([(1, "pytest [3 procs, via session]"), (2, f"npx [4 procs, via session{TAG}mcp tavily]")])
        if [p for p, _ in work] != [1] or [p for p, _ in plumb] != [2]:
            fails.append(f"split: want work [1] plumbing [2], got {work} / {plumb}")
    for f in fails:
        print(f"FAIL {f}")
    print(f"session_plumbing selftest: {'FAIL' if fails else 'OK'} ({len(fails)} failure(s))")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(selftest() if "--selftest" in sys.argv[1:] else 2)
