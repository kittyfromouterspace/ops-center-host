import Config

config :logger, level: :warning

# B-1057: `stop_vm_for_version/3` polls kernel truth for up to this long before
# it will call a reap failed, so a firecracker process that lingers a moment
# after `systemctl stop` is not misreported. Tests drive a fake adapter whose
# answer is immediate and deterministic, so there is nothing to wait for — 0
# keeps the verify semantics exactly (one check, then decide) without spending
# the production budget on every reap test.
config :fusebox, verify_stopped_budget_ms: 0
