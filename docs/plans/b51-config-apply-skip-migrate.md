# B-51: config-only applies skip bin/migrate unless the database settings changed

`apply_config` restarts the app with migrations on: `DefaultAdapter.restart_vm`
never forwarded `:run_migrations`, so `VM.restart_app` defaulted to true. A
config-only change keeps the running version, whose schema is already
migrated, so the migrate run is wasted time on every replica.

The control plane now sends `run_migrations: false` with
`migrate_if_env_changed: [prefixes]`. `apply_config` compares the env file it
captured before writing with the new content, on keys starting with those
prefixes. It migrates when any of them differ, or when there was no readable
previous env (fail toward migrating). Without the option nothing changes.
`DefaultAdapter.restart_vm` forwards the result.

Tests: the pure decision (`migrate_for_config?/3`) and apply_config handing
the decision to the adapter's restart_vm.
