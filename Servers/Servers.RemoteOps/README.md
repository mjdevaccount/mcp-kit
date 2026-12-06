# Servers.RemoteOps

A generic MCP server that lets a model operate **one remote host** through typed tool calls
against an `ops-api`-shaped HTTP control plane (health, diagnose, deploy, rollback, logs,
service start/stop, a pipeline mode switch, and an exec escape hatch).

The library ships **no consumer value**. The tool prefix, the control plane's URL, every
env-var name, the mutate gate's name, the fence's tiers and fallback window, and every
description the client sees are configuration (`RemoteOpsOptions`), referenced by NAME.

## Wiring it into a composition root

```csharp
var options = RemoteOpsOptions.FromJson(File.ReadAllText("remote-ops.json")); // throws on an unknown key
var host = new RemoteOpsHost(options);          // validates, reads the gate ONCE, builds the credential source
foreach (var m in RemoteOpsHost.ToolMethods)
    services.AddSingleton(sp => host.CreateTool(m, sp));
```

Served tool names are `{ToolPrefix}_{tool}` (`ops_health`, `ops_deploy_status`, ...).
`RemoteOpsOptions.Validate()` names EVERY problem at once, so a broken config fails at start,
not on the first call.

## Configuration

| Key | Required | Meaning |
|-----|----------|---------|
| `ToolPrefix` | yes | Lower-case prefix of every served tool name |
| `HostLabel` | no | How refusal text names the host ("the production host") |
| `MutateGateEnv` | yes | Env var that arms the mutating tools (`1`/`true`/`yes`/`on`); read once, at start |
| `Endpoint.DefaultBaseUrl` | yes | https base URL used when `BaseUrlEnv` is unset |
| `Endpoint.BaseUrlEnv` | no | Env var overriding the base URL (default `OPS_API_BASE`) |
| `Endpoint.TokenFile` / `TokenFileEnv` | no | A `KEY=value` file read per request (wins over env, so a rotated secret needs no restart); the env var overrides the path |
| `Endpoint.CfIdEnv` / `CfSecretEnv` / `ApiKeyEnv` | no | Names of the Cloudflare Access service-token pair and the app key |
| `Fence.Path` | no | The control plane's fence route (default `/ops/fence`) |
| `Fence.DeployTier` / `UiTier` / `AdhocTier` | yes | The fence tier each verb asks for |
| `Fence.TimeZone`, `Days`, `Open`, `Close` | yes | The STATIC fallback window, used only when the host's fence cannot answer |
| `Legacy.JobsDir` / `DiagnoseCommand` | no | `/ops/exec` fallbacks for a control plane that predates a read route; unset = no fallback |
| `CredentialRemedy` | no | Appended to a 401/403: what the operator does to fix credentials |
| `Tools.{Method}.Description` / `.Params` | no | Per-tool and per-parameter text; an unknown tool or parameter name is refused |

## Tools and guards

| Method | Route | Guard |
|--------|-------|-------|
| `Health` | `GET /ops/health` | read-only |
| `Diagnose` | `GET /ops/diagnose` (legacy: exec) | read-only |
| `Monitor` | `GET /ops/monitor` | read-only |
| `NetEvidence` | `GET /ops/net-evidence` | read-only |
| `FleetUpdates` | `GET /ops/fleet` | read-only |
| `Deploys` | `GET /ops/deploys` | read-only |
| `DeployStatus` | `GET /ops/jobs/{id}` (legacy: exec) | read-only |
| `Logs` | `GET /ops/logs/{service}` | read-only |
| `Deploy` | `POST /ops/deploy` (async) | gate + fence (`DeployTier`) |
| `UiDeploy` | `POST /ops/ui-deploy` (async) | gate + fence (`UiTier`) |
| `Service` | `POST /ops/service/{action}` | gate; stop/restart also fence (`AdhocTier`) |
| `Mode` | `POST /ops/mode/{state}` | gate + fence (`AdhocTier`) |
| `Exec` | `POST /ops/exec` (JSON body, never a query string) | gate + fence (`AdhocTier`) |
| `Rollback` | `POST /ops/rollback` | gate only (recovery is never fenced) |

**Mutate gate.** Every tool that changes the host is disarmed unless the env var named by
`MutateGateEnv` was set when the process started. A closed gate sends nothing and returns a
refusal naming the variable and the read-only tools. Policy: the model reads and proposes; a
human arms the acting. It is a client-side control only -- the control plane's own auth and
guards stay the authority.

**Session fence.** Before a fenced verb, the client asks the host's fence route for its tier, so
client and host read one policy. When the host cannot answer, the static window decides; it
should be configured as the host fence's superset, so a fallback only ever refuses more. Each
fenced verb takes an `emergency` reason that crosses the fence and is sent to the host to log.

**Auth.** Both layers are required: a Cloudflare Access service token (edge) and an `X-API-Key`
(origin). A missing value is reported before any request, naming every missing variable; a 403
Access page is cut to its Ray ID and App AUD; a bare Cloudflare `error code: 10xx` is reported as
a WAF/edge rejection, not a credential failure. A nonzero `/ops/exec` exit (502) is read as the
command's own exit, not an outage.
