# B-5179: the guest serial console stays on the host by default

## Problem

`Fusebox.VM.LogForwarder` tails each running VM's `serial.log` and pushes
every line, raw, to the log store. It shipped nothing while Firecracker
rejected the serial config; B-5174 fixed that config, so it ships again.
The console content is tenant-controlled. It carries ANSI codes, duplicates
what apps already ship themselves, and bypasses the app-side redaction: boot
output, a shim's `set -x` or a crash dump on stdout can carry secrets.

## Decision (owner, 2026-12-23)

Off by default, opt-in with redaction.

## Change

- `config :fusebox, :forward_serial_logs` (env `FUSEBOX_FORWARD_SERIAL_LOGS`),
  default `false`. The forwarder keeps tailing every VM so the size cap
  (`:serial_log_max_bytes`) still holds; it just does not push lines.
  `serial.log` stays readable on the host (`Fusebox.VM.logs`, boot diagnostic).
- When enabled, each line goes through `Fusebox.Redact.redact_line/1`
  before it is pushed:
  - ANSI escape sequences and other control characters are removed;
  - values after sensitive keys (`password=`, `"token": "..."`,
    `Authorization: Bearer ...`) become `[REDACTED]`;
  - passwords in URLs (`scheme://user:pass@`) become `[REDACTED]`;
  - well-known token shapes (JWTs, GitHub, AWS access key ids, `sk-` keys,
    Slack) and PEM private-key lines are redacted.
  Redaction of free text is best effort; docs/security.md says so.

## Tests first

- Default config: a line in serial.log is not pushed; the file is still
  truncated past the cap.
- Enabled: the pushed line has no ANSI codes and no secret values.
- `redact_line/1`: one case per pattern, plus ordinary lines unchanged.

## Per VM (owner, 2026-12-23)

The owner asked to enable the console for projects whose console does not
duplicate their own logs, as a default of the project type. Measured on one
fleet over the first 30 min after the rollout (counts only, no content
read): 83 % of ops_center's console lines, ~93 % of the add-on's and 15/20
of build_agent's were already in their own logs (BEAM apps ship their own);
the Laravel project shipped no logs of its own at all.

- The control plane decides per VM: deploy option `console_logs`, default by
  stack (phoenix/otp off, every other stack on), overridable per project.
- VM.Instance writes a `console_forwarding` marker in the instance dir at
  start (removed when off); LogForwarder ships a VM when the marker is there
  or the host-wide switch is on. The marker survives fusebox restarts and
  adoption; `StartIntent` persists `console_logs` for relaunches. Cold
  relaunches from the peer registry or FUSEBOX_AUTOSTART_VMS carry no
  decision and stay off until the next deploy.
- Fix on the way: the `service` tag kept the 12-hex artifact hash
  (`ops_center_<hash>`), so console lines never sat under their project.

## Three modes (owner, 2026-12-23)

"Off" dropped kernel, init, start-script and crash output along with the
duplicates. Of ops_center's console, 2,881 of the 2,928 duplicated lines
were its own logger lines (time + `[level]`); about 485 lines existed only
on the console (kernel messages, start-up output, OOM/crash lines).

`console_logs` is now `all` | `system` | `off`. `system` drops lines that
look like the app's logger output and forwards the rest. Defaults (core):
phoenix/otp `system`, every other stack `all`. The marker file holds the
mode; an empty marker (first build of this change) means `all`.
