# B-91: build with a patched OTP release

The OTP release this repository is built with is behind published OTP
advisories. Move `.tool-versions` to the newest patch release of the OTP 28
line (patch 11 of 28.5.0), which contains the fixes for all of them on this
release line.

Elixir stays: its precompiled builds are per OTP major, not per patch.

The version choice for all repositories, the list of advisories and the
operator note are in the core repository, `docs/plans/b91-otp-patch-releases.md`.

## Check

The full gate of this repository passes on the new OTP release. No behaviour
change is intended.
