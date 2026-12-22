# B-5171: SafeTar caps header data and never raises on archive bytes

## Problem

`Fusebox.SafeTar` (B-5165) reads the data of GNU long-name/long-link (`L`,
`K`) and pax (`x`, `g`) headers into memory whole. The size comes from the
archive, so a release tarball can declare gigabytes and make Fusebox
allocate them before anything is checked.

Some archive bytes also raise instead of returning an error:

- a pax `size` record that is not a number (`String.to_integer/1`);
- a negative pax `size`, which reaches a binary match with a negative size;
- corrupt gzip data (`:zlib.inflate/2` raises `:data_error`).

A raise crashes the caller instead of returning
`{:tar_extract_failed, {member, reason}}`.

## Change

- `L`/`K`/`x`/`g` data is capped at 1 MiB. A larger declared size is refused
  before any of it is read: `{member, :header_too_large}`.
- `parse_pax/2` validates every record: a decimal length that covers the
  record, a space after it, `key=value`, and a trailing newline. Any
  malformed record gives `:bad_header`. A `size` must be a non-negative
  decimal (`Integer.parse/1`, nothing left over).
- Corrupt gzip data gives `:bad_gzip` instead of a raise.
- The other parse paths (`parse_num/2`, `parse_octal/1`, the checksum) were
  reviewed. They already return `:bad_header` on bad octal, and the base-256
  form cannot produce a negative size.

Callers keep getting `{:tar_extract_failed, {member, reason}}`.

## Tests

`test/fusebox/safe_tar_test.exs`:

- an `x` header declaring 2 MiB (no data follows) is refused with
  `:header_too_large`, not `:truncated`;
- a pax record with a non-numeric length, one with a non-numeric or negative
  `size`, a truncated record and one without its newline each give
  `:bad_header`;
- corrupt gzip gives `:bad_gzip`;
- random bytes after a valid header, as member data or as pax data, give
  `:ok` or `{:error, _}` and never raise.
