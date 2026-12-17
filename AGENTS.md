# Fusebox (ops-center-host) — agent entry

The OpsCenter host agent: Firecracker VM lifecycle, image assembly,
artifact placement and HAProxy rendering on each fleet host. The control
plane holds desired state; this repo holds host primitives only.

## Quality gate

```sh
scripts/quality.sh gate
```

See [deps/ops_center_runtime/docs/quality-gate.md](deps/ops_center_runtime/docs/quality-gate.md)
for how the gate works and
[deps/ops_center_runtime/docs/agent-workflow.md](deps/ops_center_runtime/docs/agent-workflow.md)
for fleet agent-workflow conventions (ticket trailers, ship narratives).

Machine-readable repo description: `.opscenter/repo.json`.
