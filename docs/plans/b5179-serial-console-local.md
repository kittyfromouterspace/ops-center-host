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
  `serial.log` stays readable on the host (`get_vm_logs`, boot diagnostic).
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
