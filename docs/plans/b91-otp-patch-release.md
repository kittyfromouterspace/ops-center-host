# B-91: build with a patched OTP release

The OTP release this repository is built with (28.5.0.8) is behind published
OTP advisories. Move `.tool-versions` to erlang 28.5.0.11, which contains the
fixes for all of them on this release line, and move every place in code,
scripts and tests that names the default OTP version with it.

Elixir stays: its precompiled builds are per OTP major, not per patch.

The version choice for all repositories, the list of advisories and the
operator note are in the core repository, `docs/plans/b91-otp-patch-releases.md`.

## Check

The full gate of this repository passes on erlang 28.5.0.11. No behaviour change
is intended; a test that names the default version changes with it.
