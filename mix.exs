defmodule Fusebox.MixProject do
  use Mix.Project

  @version "1.1.24"

  def project do
    [
      app: :fusebox,
      version: @version,
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: releases()
    ]
  end

  def application do
    [
      # :os_mon removed (2026-06-05): its cpu_sup/memsup port programs die under
      # heavy host load and restart-escalate, crashing the whole fusebox node
      # (the build-pipeline crash-loop). Fusebox.Telemetry reads host CPU/mem/
      # disk/load from /proc instead. The `config :os_mon` disable in config.exs
      # is belt-and-suspenders in case a dep pulls it back in. See B-095.
      extra_applications: [:logger, :runtime_tools, :ssh, :inets, :mnesia],
      mod: {Fusebox.Application, []}
    ]
  end

  defp deps do
    common = [
      # Firecracker VM management
      {:firecracker, github: "seanmor5/firecracker"},

      # HTTP. req bumped to ~> 0.7 for CVE-2026-49755/49756 (patched in 0.6.1);
      # override: true because the firecracker git dep still declares ~> 0.5.
      {:req, "~> 0.7", override: true},
      # bandit bumped to ~> 1.12.5 for CVE-2026-75484/74836 (patched in 1.12.5)
      {:bandit, "~> 1.12"},

      # Cluster state (VM registry, presence-based CRDT)
      {:phoenix_pubsub, "~> 2.0"},

      # Telemetry & observability
      {:telemetry, "~> 1.0"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},

      # Serialization
      {:jason, "~> 1.2"},

      # Validation
      {:nimble_options, "~> 1.0"},

      # Cluster formation and self-healing
      {:libcluster, "~> 3.5"},

      # B-2827: the quality gate runner (scripts/quality.sh +
      # Fusebox.Steps.* execute through it).
      {:ops_center_runtime, github: "kittyfromouterspace/opscenter-runtime", tag: "v1.1.3"}
    ]

    common
  end

  defp releases do
    [
      fusebox: [
        include_executables_for: [:unix],
        applications: [runtime_tools: :permanent]
      ]
    ]
  end
end
