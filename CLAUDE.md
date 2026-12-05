# CLAUDE.md -- agent manual for mcp-kit

A PUBLIC, generic catalog: the self-refreshing MCP gateway front, generic MCP servers and their
Windows install scripts. Consumers pin a tag (`vX.Y.Z`) and reference the projects by path.

## Rules
- **No consumer knowledge.** No application, host, account, repository or market name of any
  consumer; no non-reserved email; no non-loopback/non-documentation IPv4. CI's `consumer-words`
  gate (ci-kit, deny file `ci/consumer-words.json`, sha256 digests only, never the words) and its
  history twin enforce it. A specific belongs in the consumer's config, passed in by NAME
  (`FrontConfig`, script parameters, env-var names).
- **Hosted runners only** (ubuntu-latest, windows-latest). No self-hosted runner, no merge queue.
- Branch + PR; auto-merge (`gh pr merge --squash --auto`); CI is the merge gate.
- Lock files are committed; CI restores `--locked-mode`. After a version bump:
  `dotnet restore McpKit.sln /p:RestoreForceEvaluate=true` and commit the lock files.
- A change to `Gateway.Front/` re-runs `python scripts/gateway_front_mutants.py` (each known fix
  re-broken; its tests must fail). Its `--selftest` runs in CI.
- Commits use the account's noreply identity.
