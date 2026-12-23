# B-5177: the pruner skips a tick when it cannot tell who owns the taps

`Hygiene.Pruner` builds the set of tap owners from two lookups: the kernel's
running VMs (`KernelTruth.scan/0`) and the instances still configuring
(`Fusebox.VMInstanceRegistry`). Each lookup rescues any error to `[]`. When a
lookup fails, every tap looks unowned; two such ticks in a row delete the taps
of running VMs, which lose their network. Before B-5173 one such tick was
enough.

A failed lookup means "unknown", not "no owners".

- Both lookups return `{:ok, names}` or `{:error, reason}`.
- `KernelTruth.scan/0` turns an unreadable `/proc` into `[]` (with a warning)
  rather than raising, so a rescue alone would not catch it. A new
  `KernelTruth.scan_checked/1` returns `{:error, reason}` for that case;
  `scan/0` keeps its behaviour on top of it, and the pruner uses the checked
  one.
- A pure `tick/4` (running, registered, taps, previous candidates) returns
  `{taps to delete, candidates}`. If either lookup failed it deletes nothing
  and keeps the previous candidates unchanged, so one bad tick neither deletes
  nor resets the two-strike count.
- A skipped tick logs a warning with the reason and emits
  `[:fusebox, :pruner, :skipped]`.
- The tap listing is not read on a skipped tick.

Tests first: a failed lookup (either one, or both) deletes nothing on that
tick and on the next failed one, and carries the candidates over; the normal
two-tick path is unchanged.
