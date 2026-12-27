# Secrets never reach a crash report (B-5166)

## Problem

A VM that failed to start (`link-master <tap> br-webapp: Device does not
exist`) crashed `Fusebox.VM.Instance` three times. Each crash report printed
the full GenServer state, and `state.opts` carried the RPC's `bundle_map`:
the project's secret values ended up in the log store.

The same RPC options also carry `env_content` (the whole env file) and
`boot_token`, and several processes hold them. These paths can print them:

- the GenServer crash report (state, last message, exit reason);
- the supervisor report, whose "Start Call" shows the child's start args;
- a proc_lib crash report (reason, stacktrace arguments);
- the VictoriaLogs handler, which `inspect`s any report no translator
  handled.

## Change

1. `Fusebox.Redact`: a pure deep walk that replaces the value of every
   sensitive key with `"[REDACTED]"`. It handles keyword lists, maps,
   structs, tuples, lists, atom and string keys. The keys are `bundle_map`,
   `bundle`, `env_content`, `boot_token`, `token`, `cookie`, `password`,
   `secret` and `private_key`.
2. `Fusebox.Redact.Translator`: a Logger translator installed first at
   boot. It redacts the event data and hands it to `Logger.Translator`. If
   that does not handle the event but redaction changed something, it
   returns the inspected redacted data, so the raw report never reaches a
   handler. This covers every process on the host, not one GenServer.
3. `Fusebox.VictoriaLogs.Logger` redacts report and format arguments before
   formatting, in case an event arrives untranslated.
4. `Fusebox.VM.Instance`:
   - `format_status/1` redacts state and message;
   - `bundle_map` is dropped from `state.opts` once it is written into the
     rootfs, so the running VM's process no longer holds it.

## Tests

- `Redact`: nested keyword, map, struct and tuple; string keys; untouched
  non-secret keys; no change returns the same term.
- A GenServer holding a canary secret in its state and args crashes under a
  DynamicSupervisor. The captured log has the crash and no canary.
- The VictoriaLogs handler's entry for a report with a secret has no canary.
- `Instance.format_status/1` hides `bundle_map`; the configure step's state
  has no `bundle_map` after injection.

## Out of scope

A secret passed as a bare positional argument, such as env content in a
`FunctionClauseError` stack, is not under a key and is not caught. The
callers touched here pass secrets in keyword opts.
