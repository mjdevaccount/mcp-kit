#!/usr/bin/env python
"""Does a stdio MCP server actually ANSWER? Unit tests of tool classes never ask.

WHY THIS EXISTS. A unit suite tests tool CLASSES -- that a tool method returns what it should
when called directly. It never starts a server, speaks JSON-RPC to it, and reads a reply. So the
whole transport layer -- the SDK version, the host wiring in Program.cs, the stdout discipline
that stdio depends on -- is covered by nothing. That gap is only visible when the SDK changes
(ModelContextProtocol 1.4.1 -> 2.2.0, the 2026-07-28 spec, was the first time it mattered).

THE TRAP THIS TOOL EXISTS TO NOT FALL INTO, recorded because it cost a false regression report.
The obvious harness is:

    printf '{...initialize...}\\n{...tools/list...}\\n' | dotnet Mcp.Gateway.dll

It prints NOTHING and exits 0, which reads exactly like a broken server. It is not. A redirected
file hits EOF the instant the runtime opens it, the host sees its input stream close and shuts
down before it ever serves a request. The 1.4.1 build does the identical thing — that differential
is the only reason the empty output was correctly read as a broken TEST rather than a broken SDK.
So: hold stdin OPEN until the replies are in, which is what this does and a pipeline cannot.

Two more things a naive harness gets wrong, both of which hang it forever:
  * stderr must be DRAINED. The gateway routes all logging there; fill the pipe buffer and the
    server blocks on write while we block on read.
  * reads must be on a timer. A server that never answers must FAIL, not hang a CI job.

Usage
-----
    python scripts/mcp_smoke.py --dll path/to/Server.dll
    python scripts/mcp_smoke.py --dll path/to/Server.dll --expect-tool ping --expect-tool hello
    python scripts/mcp_smoke.py --dll path/to/Server.dll --expect-count 20
    python scripts/mcp_smoke.py --selftest           # prove the checks can fail
The server runs in the caller's working directory. `probe()` is the importable form (a catalog
checker passes any argv, not only a dll).

THE SNAPSHOT CONTRACT IS NOT HERE. A committed tools snapshot is checked by ci-kit's
`ci-mcp-contract`; this probe keeps the handshake, the expected names and count, and the
annotation floor.

Every tool must also carry MCP annotations: `readOnlyHint` always, and `destructiveHint` on every tool
that is not read-only (a client that sees neither assumes the worst, or worse, nothing).

Exit codes: 0 = answered, 1 = findings, 2 = could not look (build missing,
runtime absent). A crashed probe must not read as a pass.
"""

from __future__ import annotations

import argparse
import json
import os
import pathlib
import queue
import shutil
import subprocess
import sys
import threading


#: What we claim to speak. Deliberately an OLDER revision than the SDK implements: the point of
#: the 2.2.0 upgrade was that it stays backward compatible, and a client asking for the version
#: the server prefers would never test that.
CLIENT_PROTOCOL = "2025-06-18"

#: Generous, because a cold first run JITs the whole host. A server that needs longer than this
#: to answer `initialize` is broken for a real client too.
READ_TIMEOUT_S = 45.0


class Server:
    """A live stdio MCP server. Holds stdin open, drains stderr, reads replies on a timer."""

    def __init__(self, argv: list[str], cwd: pathlib.Path | None, env: dict[str, str] | None = None) -> None:
        self.proc = subprocess.Popen(
            argv, cwd=str(cwd) if cwd else None, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, encoding="utf-8", bufsize=1,
            env={**os.environ, **env} if env else None,
        )
        self._lines: queue.Queue[str | None] = queue.Queue()
        self.stderr: list[str] = []
        threading.Thread(target=self._pump_stdout, daemon=True).start()
        threading.Thread(target=self._pump_stderr, daemon=True).start()

    def _pump_stdout(self) -> None:
        for line in self.proc.stdout:            # type: ignore[union-attr]
            self._lines.put(line)
        self._lines.put(None)                    # EOF sentinel: the server closed the channel

    def _pump_stderr(self) -> None:
        """Drained, not ignored. An undrained stderr pipe deadlocks the server mid-write."""
        for line in self.proc.stderr:            # type: ignore[union-attr]
            self.stderr.append(line.rstrip("\n"))

    def send(self, msg: dict) -> None:
        assert self.proc.stdin is not None
        try:
            self.proc.stdin.write(json.dumps(msg) + "\n")
            self.proc.stdin.flush()
        except (OSError, ValueError):   # BrokenPipeError on Linux, EINVAL on Windows
            # The server exited before (or while) we wrote. That is the same verdict as a closed
            # stdout -- "it did not speak MCP" -- so it surfaces as EOFError, which probe() wraps
            # with the server's stderr. Raw, it escaped probe() as a traceback: the selftest's
            # "process that exits at once" case lost the race (2026-11-14).
            raise EOFError("server closed stdin before the request was written") from None

    def read_reply(self, want_id: int) -> dict:
        """Next reply carrying `want_id`. Notifications and logs in between are skipped."""
        while True:
            try:
                line = self._lines.get(timeout=READ_TIMEOUT_S)
            except queue.Empty:
                raise TimeoutError(
                    f"no reply to id={want_id} within {READ_TIMEOUT_S:.0f}s") from None
            if line is None:
                raise EOFError(f"server closed stdout before replying to id={want_id}")
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                # THE stdio CARDINAL SIN, and worth naming precisely: anything written to stdout
                # that is not a JSON-RPC frame corrupts the channel for every real client.
                raise ValueError(f"non-JSON on the protocol channel: {line[:200]!r}") from None
            if msg.get("id") == want_id:
                return msg

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
            self.proc.wait(timeout=10)
        except Exception:
            self.proc.kill()


def handshake(srv: Server) -> tuple[dict, list[dict]]:
    """initialize -> initialized -> tools/list. Returns (initialize result, tools)."""
    srv.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": CLIENT_PROTOCOL,
        "capabilities": {},
        "clientInfo": {"name": "mcp_smoke", "version": "1"},
    }})
    init = srv.read_reply(1)
    if "error" in init:
        raise RuntimeError(f"initialize failed: {init['error']}")

    srv.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    srv.send({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
    listed = srv.read_reply(2)
    if "error" in listed:
        raise RuntimeError(f"tools/list failed: {listed['error']}")
    return init.get("result", {}), listed.get("result", {}).get("tools", [])


class HandshakeFailed(RuntimeError):
    """A failure that carries the SERVER's own stderr, not just our view of the silence.

    Without this the probe reports "server closed stdout before replying to id=1" and throws away
    the traceback that says why — reproducing exactly the failure mode worth ending: a message that names a cause it did not measure. The server's stderr is the diagnostic;
    a probe that discards it makes the reader guess.
    """

    def __init__(self, why: str, stderr: list[str]) -> None:
        tail = [ln for ln in stderr if ln.strip()][-15:]
        detail = ("".join(chr(10) + "    | " + ln for ln in tail)
                  if tail else chr(10) + "    | (the server wrote nothing to stderr either)")
        super().__init__(f"{why}{chr(10)}  the server's own output:{detail}")


def probe(argv: list[str], expect: list[str], cwd: pathlib.Path | None = None,
          env: dict[str, str] | None = None,
          expect_count: int | None = None) -> tuple[list[str], list[dict]]:
    """(findings, tools as served). An empty findings list means the server answered correctly."""
    srv = Server(argv, cwd, env)
    try:
        result, tools = handshake(srv)
    except (EOFError, TimeoutError, RuntimeError, ValueError) as e:
        # Wrapped HERE, where the server object is still in scope and its stderr is readable.
        # The caller only ever sees HandshakeFailed, which is why it can afford a single except.
        raise HandshakeFailed(str(e), srv.stderr) from None
    finally:
        srv.close()

    findings: list[str] = []
    names = sorted(t.get("name", "?") for t in tools)

    if not tools:
        findings.append("the server answered tools/list with ZERO tools — it is running but "
                        "exposes nothing, which no unit test would notice")

    negotiated = result.get("protocolVersion")
    if not negotiated:
        findings.append("initialize returned no protocolVersion")

    missing = [t for t in expect if t not in names]
    if missing:
        findings.append(f"expected tool(s) absent from tools/list: {missing}")

    # A tool with no description is a tool a model cannot choose correctly.
    undescribed = sorted(t.get("name", "?") for t in tools if not (t.get("description") or "").strip())
    if undescribed:
        findings.append(f"tool(s) exposed with an empty description: {undescribed}")

    findings.extend(annotation_findings(tools))

    if expect_count is not None and len(tools) != expect_count:
        findings.append(f"expected {expect_count} tool(s), the server listed {len(tools)}")

    return findings, tools


def annotation_findings(tools: list[dict]) -> list[str]:
    """Every tool says whether it is read-only, and every other tool whether it is destructive."""
    out: list[str] = []
    for t in sorted(tools, key=lambda t: t.get("name", "?")):
        ann = t.get("annotations") or {}
        if not isinstance(ann.get("readOnlyHint"), bool):
            out.append(f"{t.get('name', '?')}: no readOnlyHint annotation")
        elif ann["readOnlyHint"] is False and not isinstance(ann.get("destructiveHint"), bool):
            out.append(f"{t.get('name', '?')}: mutating tool without a destructiveHint annotation")
    return out


#: A stdio server that answers `initialize` and lists the tools in $FAKE_TOOLS. Selftest only.
FAKE_SERVER = chr(10).join([
    "import json, os, sys",
    "tools = json.loads(os.environ['FAKE_TOOLS'])",
    "for line in sys.stdin:",
    "    msg = json.loads(line)",
    "    if msg.get('method') == 'initialize':",
    "        out = {'protocolVersion': '2025-06-18', 'capabilities': {'tools': {}},",
    "               'serverInfo': {'name': 'fake', 'version': '0'}}",
    "    elif msg.get('method') == 'tools/list':",
    "        out = {'tools': tools}",
    "    else:",
    "        continue",
    "    sys.stdout.write(json.dumps({'jsonrpc': '2.0', 'id': msg['id'], 'result': out}) + chr(10))",
    "    sys.stdout.flush()",
])


def selftest() -> int:
    """Prove each check can FAIL. A probe that cannot fail is not evidence."""
    fails: list[str] = []

    # 1. A command that is not a server at all must be reported, never hang.
    try:
        probe([sys.executable, "-c", "import sys; sys.exit(0)"], [])
        fails.append("a process that exits without speaking MCP was accepted as healthy")
    except HandshakeFailed:
        pass

    # 2. Junk on stdout must be caught as channel corruption, not parsed as a reply. This is the
    #    failure mode the gateway's own "never write to stdout" comment exists to prevent. The
    #    CLASS of failure is asserted, not merely that something failed — "the server died" and
    #    "the server corrupted the protocol channel" call for opposite fixes.
    noisy = ("import sys,time" + chr(10) +
             "print('hello from a stray Console.WriteLine')" + chr(10) +
             "sys.stdout.flush()" + chr(10) + "time.sleep(2)")
    try:
        probe([sys.executable, "-c", noisy], [])
        fails.append("non-JSON on the protocol channel was not reported")
    except HandshakeFailed as e:
        if "non-JSON on the protocol channel" not in str(e):
            fails.append(f"stdout junk was reported, but not as channel corruption: {e}")

    # 3. The failure message must CARRY the server's stderr. Without this the probe reports its
    #    own view of the silence and discards the traceback that says why — which is how a CI
    #    failure becomes a guess. Regression-tested because it already happened once.
    talky = ("import sys,time" + chr(10) +
             "sys.stderr.write('BOOTSTRAP EXPLODED: no config key' + chr(10))" + chr(10) +
             "sys.stderr.flush()" + chr(10) + "sys.exit(3)")
    try:
        probe([sys.executable, "-c", talky], [])
        fails.append("a server that died during startup was accepted as healthy")
    except HandshakeFailed as e:
        if "BOOTSTRAP EXPLODED" not in str(e):
            fails.append("the failure did not carry the server's stderr, so the reader has to "
                         f"guess why it died: {e}")

    # 4-7 run against a FAKE server that speaks just enough MCP to list the tools it is handed,
    # so the contract checks are proven able to fail without a dotnet build.
    def fake(tools: list[dict], expect_count: int | None = None) -> tuple[list[str], list[dict]]:
        return probe([sys.executable, "-c", FAKE_SERVER], [], env={"FAKE_TOOLS": json.dumps(tools)},
                     expect_count=expect_count)

    def tool(name: str, read_only: bool, destructive: bool | None = None, desc: str = "d") -> dict:
        ann: dict = {"readOnlyHint": read_only}
        if destructive is not None:
            ann["destructiveHint"] = destructive
        return {"name": name, "description": desc, "inputSchema": {"type": "object"}, "annotations": ann}

    base = [tool("svc_health", True, False), tool("svc_exec", False, True)]
    try:
        # 4. Both directions: a clean, annotated list at the expected count must PASS.
        found, _ = fake(base, expect_count=2)
        if found:
            fails.append(f"a clean tools/list produced findings: {found}")
        # 5. Missing annotations, and a wrong tool count, are findings.
        found, _ = fake([{"name": "bare", "description": "d", "inputSchema": {"type": "object"}},
                         tool("mutator", False)], expect_count=5)
        joined = chr(10).join(found)
        for want in ("bare: no readOnlyHint", "mutator: mutating tool without a destructiveHint",
                     "expected 5 tool(s)"):
            if want not in joined:
                fails.append(f"finding not raised: {want!r} (got {found})")
    except HandshakeFailed as e:
        fails.append(f"the fake server itself failed, so the contract checks proved nothing: {e}")

    for f in fails:
        print(f"selftest: {f}")
    print("mcp_smoke: selftest OK" if not fails else "mcp_smoke: SELFTEST FAILED")
    return 1 if fails else 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--dll", default=None, help="the server's built dll (required unless --selftest)")
    ap.add_argument("--expect-tool", action="append", default=[])
    ap.add_argument("--expect-count", type=int, default=None,
                    help="fail unless tools/list returns exactly this many tools")
    ap.add_argument("--toolsets", default=None,
                    help="MCP_TOOLSETS for the server (e.g. all, hello); default: the server's own")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args(argv)

    if args.selftest:
        return selftest()

    if not args.dll:
        print("mcp_smoke: --dll is required -- DID NOT LOOK")
        return 2
    if not shutil.which("dotnet"):
        print("mcp_smoke: dotnet not on PATH — DID NOT LOOK")
        return 2
    dll = pathlib.Path(args.dll)
    if not dll.is_file():
        print(f"mcp_smoke: {dll} not built — DID NOT LOOK (run `dotnet build` first)")
        return 2

    env = {"MCP_TOOLSETS": args.toolsets} if args.toolsets is not None else None
    try:
        findings, tools = probe(["dotnet", str(dll)], args.expect_tool, env=env,
                                expect_count=args.expect_count)
    except HandshakeFailed as e:
        print(f"mcp_smoke: the server did not complete the handshake: {e}")
        return 1
    names = sorted(t.get("name", "?") for t in tools)

    if findings:
        print(f"mcp_smoke: {dll.name} answered, but:")
        for f in findings:
            print(f"  - {f}")
        return 1
    print(f"mcp_smoke: {dll.name} completed the handshake and exposed {len(names)} tool(s)")
    print("  " + ", ".join(names))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
