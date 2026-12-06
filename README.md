# mcp-kit

Reusable pieces for running local [Model Context Protocol](https://modelcontextprotocol.io) servers
on a Windows workstation, in C# (.NET 10) and PowerShell.

| piece | what it is |
|---|---|
| `Gateway.Front/` (`Mcp.Gateway.Front`) | A **self-refreshing front** for a stdio MCP gateway. A client launches the front; the front serves the session through a child process running the build a pointer file (`current.txt`) names, and swaps to a newly registered build without the client restarting: the initialize handshake is replayed to the new child, in-flight calls drain on the old one, a new build that dies within a probation window sends the session back to the old child. Children run in a Windows job object, so they never outlive the front. |
| `Servers/Servers.Gemini` | MCP tools over Google Vertex AI (Gemini): query, grounded web search, read a URL, extract, vision. |
| `Servers/Servers.RemoteOps` | A generic remote-ops MCP server over an `ops-api`-shaped HTTP control plane behind Cloudflare Access. Reads (health, diagnose, logs), async deploy/rollback, service/mode/exec, a mutate gate armed only out-of-band, and a market-hours fence that asks the host first. Prefix, endpoint, env-var names, gate, fence tiers/window and all tool text are consumer config (`RemoteOpsOptions`); see its README. |
| `Servers/Servers.Hello` | A one-tool sample server. |
| `Core/` | Shared project home. |
| `scripts/gateway-pointer-write.ps1` | Atomically points `current.txt` at a new build, retrying a pointer another process holds open, never leaving a `.tmp`. |
| `scripts/gateway-live-prune.ps1` | Prunes old builds under the live directory, never one a running front may still load. |
| `scripts/sync-gateway-slot.ps1` | Copies a build into a FIXED directory (for clients that remember one launch path), over DLLs that running processes hold open, all or nothing. |
| `tools/scoped_search.py` | Searches MANY git checkouts at once: tracked files only (`git grep`, or a ref such as `origin/main`), bounded (jobs, per-checkout timeout, result cap that counts what it cut) and with no orphans (Windows kill-on-close job objects; Linux death signal). Checkouts come from a JSON config or `--root` + `--repos`; exit 0 hits / 1 none / 2 could not look. Stdlib only; `search()` is importable for an MCP wrapper. |
| `scripts/gateway_front_mutants.py` | Re-breaks each known Gateway.Front fix by a named source mutation and requires the tests that claim it to fail. |

### Scheduled-task tooling (Windows workstation)

| piece | what it is |
|---|---|
| `scripts/_registrar.ps1` | `Invoke-TaskRegistrar`: the one body behind a consumer's `register-*-task.ps1`. Registers, `-Check`s or `-Remove`s a hidden task (daily + logon catch-up, repeating, or both), with a payload script or a Python detector (`-PythonScript`, pin-checked against the caller's `$McpKitPinFile`), refuses any baked path inside a git worktree, compares triggers/settings/clock on `-Check`, and can test-run the payload before scheduling it. |
| `scripts/register-tasks.ps1` | Every task a consumer schedules, from ONE values file: `-Values <tasks.json> [-Task a,b] [-Check|-Remove|-List]`. A row is `Invoke-TaskRegistrar`'s parameters in snake_case (+ `preflight_selftest`: python scripts whose `--selftest` must pass first); tokens `{root}` and `{kit}` only; an unknown key or token is refused. Each row runs in its own process, every row is attempted, exit = the worst row's. |
| `scripts/lint_registrars.py` | Every task a consumer declares describes what it registers: `--root <dir>` reads its TRACKED `register-*.ps1` (R1 description reachable, R2 header, R3-R6 inline or by delegating to `_registrar.ps1`, R8 locked interpreter) and `tasks.json` rows (R1, the logon_delay/repetition choice, R8, duplicate names); `--reader <file>` adds R7 (every status file is named by the consumer's reader). `_registrar.ps1` itself is audited once for R3-R6. A values file that does not parse, or a helper it cannot read, is BLIND (exit 2); findings exit 1. |
| `scripts/run-hidden.vbs` | The task action: `wscript.exe run-hidden.vbs [/run:<name>] <payload.ps1> [args]` runs PowerShell with no window, propagates the exit code, and writes a run record per run (`%USERPROFILE%\.claude\task-runs\<name>.json`; the name defaults to the payload's base name, `/run:` gives one shared payload a record per task). |
| `scripts/run-python-task.ps1` (+ `_githead.ps1`) | The ONE task payload for a Python detector: `-Script <py> -Unchecked '<what goes unchecked>' [-Project <dir with .venv>] [-PinFile <consumer's kit pin>] [--args ...]`. Runs the consumer's locked venv, exit codes unchanged; refuses (exit 2) when the kit checkout is not at the consumer's pin, read from git's files (`Get-GitHead`), never a git process per run. `_registrar.ps1 -PythonScript/-PythonArgs/-PythonUnchecked` registers it as a NAMED run. |
| `scripts/task-registry-audit.ps1` (+ `_desktop_tasks.ps1`) | The scheduled-task audit: every task whose action matches the consumer's `ours` regex must be recreated by some tracked `register-*.ps1` or `tasks.json` row (`register-tasks.ps1`) under `repo_root`, healthy (exit 1 from a tracked detector is findings, not failure), running a payload inside a checkout that exists, and able to fire (trigger ticked, not expired, not cut short); a declared Claude desktop task (`desktop_decl`) must exist, be enabled, on schedule and not silent. `-Config <json>` `{repo_root, ours, desktop_decl}`; writes a status file; exit 0/1/2. |
| `scripts/run-hidden-watch.ps1` | Kills a payload tree that outlives its limit, with an append-only audit row. |
| `scripts/checkout-sync.ps1` (+ `_checkout_sync.ps1`) | Fast-forwards the primary checkouts the tasks run (`-ListFile` rows: `{repo, branch?, venv?, pin?}`); a `pin` row detaches a checkout at the `<tag> <sha>` its consumer pins. Never a stash, reset or branch switch: anything else is a finding with its reason. Optional `-PluginCheck <checker.py>` for code a checkout does not cover. |
| `scripts/_pyshim.ps1` | The locked-interpreter resolver for task shims: `Resolve-LockedPython` / `Invoke-LockedPython` run the calling script's `.venv` in ONE process, fail closed to the launcher when a probe disagrees; `Sync-LockedPython` for hand-run registrars. |
| `scripts/_native.ps1` + `native-call-lint.ps1` | `Invoke-Native` / `Invoke-NativeBounded`: native calls with stderr captured safely under `$ErrorActionPreference='Stop'`, and a lint that holds every script to it (`-Root <consumer> -LoadLines <file>` scans a consumer). |
| `scripts/_status.ps1` | `Write-PostureStatus`: BOM-free, atomically replaced JSON status files. |
| `scripts/spawn.py` | The console-safe spawn wrapper (never a visible window from a console-less parent) and its ruff `TID251` shrink-only baseline check: `--check --root <consumer> [--against <ref>]`. |
| `scripts/mcp_smoke.py` | Starts a stdio MCP server, handshakes it, checks expected tool names/count and the annotation floor: `--dll <Server.dll>`; `probe()` importable. |
| `scripts/docker-desktop-start.ps1` | Starts Docker Desktop through a one-shot scheduled task, outside an app container that breaks its sockets. |

### Shared libraries (v0.3.0 - v0.7.0)

| piece | what it is |
|---|---|
| `scripts/gh_net.py` | `gh` over a network that blinks: `read()` retries a READ while it blinks (network / gateway / an unstarted `gh.exe`), bounded; `whoami()` probes auth through a ~1 min blink; `why()` names network vs auth vs rate limit. Needs `tenacity` (the caller's lock; this kit's own CI lock is `scripts/uv.lock`). |
| `scripts/_locked_venv.py` | `require("pkg", venv=<project>/.venv)`: a bare `python <script>` whose dependency only the caller's locked venv carries re-runs the same argv under that venv; missing venv = exit 2 naming `uv sync --locked`. |
| `scripts/cli_auth.py` | Is the terminal `claude` CLI still signed in? Key presence + refresh-token expiry from the credentials file, never a token value; `lines()` for a brief. |
| `scripts/_hookform.ps1` | `ConvertTo-ExecHook` / `Format-Hook`: a settings.json hook written in exec form (command + args, no shell) from one command string, and read back for drift. |
| `scripts/crash_exit.py` | `install()`: an uncaught exception -- a failed import at load time included -- exits 2 ("could not look") with one stderr line, never Python's 1 ("findings"); `SystemExit` passes through. Stdlib; import it or load it by path (`runpy.run_path`) under `python -I`. |
| `scripts/_gh_read.ps1` | `Read-GitHubApi <path>`: the GitHub REST read for PowerShell -- authenticated `gh api` first (bounded by wall clock), anonymous only as fallback; `.Json` / `.Via` / `.Error`, every miss in its own words, IPv4 masked. Load after `_native.ps1`. |
| `scripts/handoff_history.py` | A keyed note store never loses a replaced note: `on_write()` archives the previous text to an append-only, size-bounded JSONL and warns when a DIFFERENT writer (Claude Code host session, CLI session, then cwd) replaces it; `history_path(state, env_name=...)`, `format_history()`. Stdlib. |
| `scripts/session_plumbing.py` | Which child processes of a Claude Code CLI are its own MCP servers and hooks (declared in its config files), not a running tool call: `signatures()`, `match()`, `split()`. Stdlib. |
| `scripts/transcript_tokens.py` | Where a Claude Code workstation's tokens go, from its transcripts: `scan(days, now, projects)` -> per-session weight (Opus-input equivalents, `MODEL_X`), peak/last context and first call, ONE count per message id across continued/forked files (newest file owns it; `copies` counts the drops); pure `judge()` (live-big, ceiling-blind against a ceiling hook's log via `read_ceiling_log()`, concentration) and `floor()` (first-call context rise). The caller owns targets, ledgers and status files. Needs `mcp-catalog` for the walk (the caller's lock). |
| `scripts/stack_registry.py` | The ONE list of repos a stack is made of, validated whole or refused (exit 2 / `RegistryError`, never a partial list): `load()`, `stack(tag)`, `slugs()`, `archived_slugs()`, `renovate_optouts()`, `parks()`, `vocabulary()`; CLI `--list` / `--parked`. The hosts, home hosts, non-repo consumers and watch tags are the FILE's own `vocab`; the file is `path=`, `--registry` or `$STACK_REGISTRY`, never guessed. Stdlib. |

A consumer loads these from its pinned kit checkout and passes every specific (task names, list
files, status paths) as parameters. Exit codes everywhere: 0 clean, 1 findings, 2 could not look.

Every script has a `-SelfTest` / `--selftest`.

## Configuration: the host owns every name

The library knows no secret, endpoint or switch name. The host that launches the front passes them:

```csharp
using Mcp.Gateway.Front;

if (FrontInfo.IsServeMode(args))
    return await MyServer.RunAsync(FrontInfo.HostArgs(args));   // the child: the MCP server itself

return await GatewayFront.RunAsync(typeof(MyServer).Assembly.Location, new FrontConfig
{
    ReloadNames = ["MY_API_KEY", "MY_MUTATE"],   // refreshed from the Windows User/Machine scope at each spawn
    GateNames   = ["MY_MUTATE"],                 // fail closed: never armed in a session launched unarmed
    ProductName = "my-mcp gateway",              // how the front names itself in client-visible errors
});
```

Environment overrides read at launch: `MCP_GATEWAY_RELOAD_ENV`, `MCP_GATEWAY_GATE_ENV`,
`MCP_GATEWAY_RELOAD_ADD` (comma-separated names), `MCP_GATEWAY_ENV_FROM_SCOPE=1`. Values are never
logged; reports carry names only. The Gemini server reads `GEMINI_API_KEY`, `GEMINI_DEFAULT_MODEL`
and `GEMINI_VERTEX_BASE`.

## Consuming it

Releases are git tags (`vX.Y.Z`). A consumer pins a tag and its commit, checks this repository out
beside its own, and references the projects by path, for example:

```xml
<ProjectReference Include="$(McpKitRoot)\Gateway.Front\Gateway.Front.csproj" />
```

Each project commits its `packages.lock.json`; restore with `--locked-mode`.

## Build and test

```
dotnet restore McpKit.sln --locked-mode
dotnet build McpKit.sln -c Release --no-restore
dotnet test McpKit.sln -c Release --no-build
```

The Gateway.Front tests that need Windows (job objects, PE checks, the User-scope environment) are
`[WindowsFact]`: elsewhere they report skipped, and CI's Windows job fails if any of them skips.

## License

MIT
