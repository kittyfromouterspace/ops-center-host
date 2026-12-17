# `:haproxy_integration` is the B-605 real-reload harness — it needs a real
# haproxy binary + socket and is opt-in (dev laptops have no haproxy). Run it on a
# host with haproxy via `mix test --include haproxy_integration`.
# `:sudo_mount` is the B-2848 real-mount harness — it needs passwordless sudo
# (the fusebox user's NOPASSWD sudo on hosts). Local dev without it skips.
ExUnit.start(exclude: [:haproxy_integration, :sudo_mount])
