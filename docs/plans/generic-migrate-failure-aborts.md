# A failed migration stops a non-BEAM start

## Problem

`VM.generic_restart_cmd/2` (laravel, php_plain, nextjs, flask, custom)
runs `bin/migrate` and, when it fails, prints the log tail and starts the
new release anyway. The new code then runs against a schema it was not
written for. The profile contract (`docs/profiles.md` in core) already says
`bin/migrate` must exit non-zero on real failure, implying the start stops;
`bin/prestart` failures already stop it.

## Change

In the generic restart script, a non-zero `bin/migrate` exits 1 after the
log tail, before prestart and daemon, exactly like a prestart failure. The
swap fails with the tail in `last_swap_error`; the reconciler's normal
failure handling applies (the rollout does not continue to the next
replica).

The BEAM path (`restart_app` for phoenix/otp) is unchanged here: it has its
own failure history (heart, wedged VMs) and carries OpsCenter itself; a
separate ticket decides it.

## Tests

`test/fusebox/image_layout_test.exs`: the migrate failure branch of the
generic command exits non-zero, and does so before the daemon starts.
