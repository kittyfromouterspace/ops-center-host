# B-44: run_cron_command (host half of command crons)

Core's plan: ops-center `docs/plans/b44-cron-commands.md`.

`Fusebox.ControlPlane.run_cron_command(slug, vm_ip, spec)` runs one declared
command in a running VM of `slug` on this host:

- validates the spec itself: argv is a list of 1 to 32 strings, each 1 to
  1024 bytes, no control characters; `timeout_s` 1 to 3600. Anything else is
  refused before anything runs. The host does not trust the control plane's
  caps.
- finds the VM by project prefix and address; a VM of another project, or
  none, is refused.
- runs as root over the per-VM key: `cd /opt/app`, the existing non-root
  launch shim (`run_as`, `APP_RUN_USER`), `/etc/app.env` exported, then
  `run_as timeout -s KILL <s> '<argv>'... >/dev/null 2>&1`. Every argument is
  single-quoted, so nothing is interpolated. Output is discarded (never
  returned, stored or logged).
- returns `{:ok, %{exit_code, timed_out, duration_ms}}`,
  `{:error, {:not_started, reason}}` (refused, no VM, SSH connect/session/exec
  request failed) or `{:error, {:lost, reason}}` (started, then the result
  was lost).

Tests first: refusals, quoting, VM lookup, error classification.
