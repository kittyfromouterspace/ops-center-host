# B-5173, B-5174, B-5176: a VM never starts without its network

Seen on an install running v1.1.28 (2026-12-22): a Laravel VM booted with no
eth0, was unreachable ("No route to host"), and was briefly reported healthy;
earlier, a missing overlay bridge crashed the VM process; and no VM had a
serial log.

## B-5173: the pruner deletes a starting VM's tap

`Hygiene.Pruner` (every 60 s) reads the running VMs from `KernelTruth.scan/0`,
then lists `t-*` taps, and deletes every tap no running VM owns.
`VM.Instance` creates the tap before the VMM process exists. A tick that
scans VMs just before `vm-start` and taps just after `tap-add` deletes the new
VM's tap (seen 70 ms after its creation). Firecracker's
`PUT /network-interfaces/eth0` then fails, `Firecracker.apply/1` records the
error in `fc.errors`, nobody reads it, and the VM boots without a NIC.

- Owners are the kernel's running VMs plus every name registered in
  `Fusebox.VMInstanceRegistry` (an instance registers before it configures).
- Two strikes: a tap is deleted only when it was already unowned on the
  previous tick. Pure planning function `plan/3` (owners, taps, previous
  candidates) -> {delete, candidates}, so the rule is testable.
- `VM.Instance`: after `Firecracker.apply/1`, an error for
  `:network_interfaces` (or `:drives`) stops the start. The scope is stopped
  and the instance cleaned up, with `{:stop, {:vm_config_failed, errors}}`,
  instead of booting a VM with no NIC.

## B-5174: serial log

The firecracker dep sends `PUT /serial {"output_path": ...}`; Firecracker
1.17 wants `serial_out_path` and rejects the request, so no serial log. The
dep is not ours: `VM.Instance` no longer configures `:serial` through it and
sends `PUT /serial {"serial_out_path": ...}` itself after `apply/1`. A failure
is a logged warning with the response, never fatal.

## B-5176: tap setup failures crash the process

`ensure_tap/2` and `ensure_cluster_tap/4` match `:ok = sudo(...)`, so a
missing overlay bridge (`link-master ... Device does not exist`) crashed
`VM.Instance` with a badmatch. Now:

- a missing bridge (checked under the net class dir, injectable for tests)
  returns `{:error, {:cluster_bridge_missing, bridge}}` before any tap is
  created;
- any other failed step returns `{:error, {:tap_setup_failed, step, reason}}`;
- `:configure` stops with that reason; `terminate/2` (VM not running) cleans
  up the instance, taps included.

## Tests

- Pruner `plan/3`: a tap unowned once survives; unowned twice is deleted; a
  registry-owned tap survives.
- `VM.Instance.config_errors/1`: network/drive errors are fatal, others not.
- `VM.Instance.serial_body/1` uses `serial_out_path`.
- `VM.Instance.setup_cluster_tap/5` and `setup_tap/3` with injected sudo and
  net dir: missing bridge -> error with no tap-add; a failing step -> error
  with the step.
