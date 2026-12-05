# mcp-kit

Reusable pieces for running local [Model Context Protocol](https://modelcontextprotocol.io) servers
on a Windows workstation, in C# (.NET 10) and PowerShell.

| piece | what it is |
|---|---|
| `Gateway.Front/` (`Mcp.Gateway.Front`) | A **self-refreshing front** for a stdio MCP gateway. A client launches the front; the front serves the session through a child process running the build a pointer file (`current.txt`) names, and swaps to a newly registered build without the client restarting: the initialize handshake is replayed to the new child, in-flight calls drain on the old one, a new build that dies within a probation window sends the session back to the old child. Children run in a Windows job object, so they never outlive the front. |
| `Servers/Servers.Gemini` | MCP tools over Google Vertex AI (Gemini): query, grounded web search, read a URL, extract, vision. |
| `Servers/Servers.Hello` | A one-tool sample server. |
| `Core/` | Shared project home. |
| `scripts/gateway-pointer-write.ps1` | Atomically points `current.txt` at a new build, retrying a pointer another process holds open, never leaving a `.tmp`. |
| `scripts/gateway-live-prune.ps1` | Prunes old builds under the live directory, never one a running front may still load. |
| `scripts/sync-gateway-slot.ps1` | Copies a build into a FIXED directory (for clients that remember one launch path), over DLLs that running processes hold open, all or nothing. |
| `tools/scoped_search.py` | Searches MANY git checkouts at once: tracked files only (`git grep`, or a ref such as `origin/main`), bounded (jobs, per-checkout timeout, result cap that counts what it cut) and with no orphans (Windows kill-on-close job objects; Linux death signal). Checkouts come from a JSON config or `--root` + `--repos`; exit 0 hits / 1 none / 2 could not look. Stdlib only; `search()` is importable for an MCP wrapper. |
| `scripts/gateway_front_mutants.py` | Re-breaks each known Gateway.Front fix by a named source mutation and requires the tests that claim it to fail. |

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
