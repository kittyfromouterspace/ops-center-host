# B-5178: the loopback SSH tests hang the gate; ssh_exec's timeout is not honoured while connecting

## The hang

`per_vm_ssh_key_test.exs` (loopback describe) timed out after 60 s in two
full gate runs. ExUnit's stack shows the test process in its setup, in
`System.cmd("ssh-keygen", ...)` for the daemon's host key, not in
`Fusebox.SSH`.

The setup's directory is `System.tmp_dir!()/b2848-loopback-<n>` with
`n = :erlang.unique_integer([:positive])`. That number is unique only within
one VM run and starts low again in the next, and the directory is never
removed (85 were left on one developer machine). When a run lands on a number
an earlier run used, the host key already exists and `ssh-keygen` asks
"Overwrite (y/n)?" on its stdin, which `System.cmd` keeps open: the setup
waits until ExUnit kills it.

Fix: the setup makes a fresh directory with a random name and removes it in
`on_exit`.

## The connect timeout

Checked on the way: against a peer that accepts TCP and never answers,
`ssh_exec(..., timeout: 1_000)` returns `{:error, {:ssh_connect_failed,
:timeout}}` only after 10 s. Every `:ssh.connect` in `Fusebox.SSH` passes the
fixed `connect_timeout: 10_000`, which in OTP's ssh also bounds the
handshake, whatever the caller asked for.

Fix: `connect_timeout` is `min(10_000, timeout)` in `ssh_exec`,
`ssh_exec_streaming` and `scp_to`. Callers asking for more than 10 s keep
today's behaviour.

Tests first: a stalled peer with `timeout: 1_000` gets an error within 3 s.
