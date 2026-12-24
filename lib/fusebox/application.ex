defmodule Fusebox.Application do
  @moduledoc false

  use Application

  require Logger

  # B-097 #7: the artifact hash this BEAM is *actually running*. Captured
  # ONCE at boot from /etc/fusebox/deployed_hash — the file the bare-metal
  # deploy writes when it stages a release. Because the deploy writes the
  # new hash BEFORE the (load-gated) self-restart fires, a fresh per-
  # heartbeat read of that file reports the STAGED version even when the
  # daemon never restarted onto it → phantom convergence (the 2026-06-08
  # "fusebox version switch stuck": deployed_hash=new, daemon still old).
  # Capturing at boot pins observed_version to what this BEAM loaded, so a
  # staged-but-not-restarted daemon reports the OLD hash and the reconciler
  # keeps retrying the deploy (which reschedules the restart) instead of
  # declaring false victory. A restart re-runs start/2 and re-captures.
  @running_hash_file "/etc/fusebox/deployed_hash"

  @impl true
  def start(_type, _args) do
    capture_running_artifact_hash()

    # B-5166: before any handler is added, so no crash report on this host
    # ever carries a project's secrets (bundle_map, env_content, boot_token).
    Fusebox.Redact.install()

    # Install VictoriaLogs logger handler
    install_logger_handler()

    children =
      [
        # Persistent local database (Mnesia)
        Fusebox.DB,

        # Security event buffer (Falco + PeriodicScanner → OpsCenter)
        Fusebox.Security.EventBuffer,

        # Periodic security scanner (process, network, FIM, SSH, config drift)
        Fusebox.Security.PeriodicScanner,

        # B-094: watch the host Meilisearch snapshot dir; content-address +
        # distribute new snapshots to peers. No-op until enabled (gated).
        Fusebox.MeilisearchSnapshot.Publisher,

        # B-302: async host-local build→serve transport cycle runner. Idle until the
        # controller triggers it via a short start_cycle RPC — keeps the long
        # quiesce/send work off the cross-host RPC path (no :nodedown).
        Fusebox.MeiliTransport,

        # Telemetry supervisor (poller + handlers)
        Fusebox.Telemetry,

        # Forward [:fusebox, *] events to OpsCenter /api/internal/telemetry (B-005)
        Fusebox.TelemetryForwarder,

        # Log shipper for VictoriaLogs
        Fusebox.VictoriaLogs.LogShipper,

        # PubSub for VMRegistry presence replication
        {Phoenix.PubSub, name: Fusebox.PubSub},

        # Registry for VM instance lookup by name
        {Registry, keys: :unique, name: Fusebox.VMInstanceRegistry},

        # Registry for log streamer lookup by VM name
        {Registry, keys: :unique, name: Fusebox.LogStreamerRegistry},

        # Cluster-wide VM state (Phoenix Presence CRDT)
        Fusebox.VMRegistry,

        # Cluster formation and self-healing (libcluster)
        {Cluster.Supervisor,
         [Application.get_env(:libcluster, :topologies, []), [name: Fusebox.ClusterSupervisor]]},

        # Cluster membership API (peers/connected_peers used by Scheduler, Deploy, etc.)
        Fusebox.ClusterConnector,

        # Capacity tracking and VM placement
        Fusebox.Scheduler,

        # Named operation locks
        Fusebox.LockManager,

        # DynamicSupervisor for VM instances
        {Fusebox.VM.Supervisor, []},

        # Forward VM serial console logs to VictoriaLogs
        Fusebox.VM.LogForwarder,

        # FIFO-based readiness signal handling
        Fusebox.ReadinessServer,

        # Cross-node file operations
        Fusebox.FileTransfer,

        # Task supervisor for async operations
        {Task.Supervisor, name: Fusebox.TaskSupervisor},
        # B-44: running cron commands per VM, so a VM stop can drain them first
        Fusebox.CronCommand,

        # Minimal HTTP server for VM init scripts
        {Bandit,
         plug: Fusebox.HttpRouter,
         port: Fusebox.Config.http_port(),
         ip: parse_ip(Fusebox.Config.http_bind_ip()),
         scheme: :http},

        # Cluster-aware VM autostart on boot
        Fusebox.Autostart,

        # Defense-in-depth: periodically stop stale VMs left by failed deploys
        Fusebox.StaleVmReaper,

        # Bootstrap watchdog: ensures the OpsCenter control-plane VM is
        # running. Breaks the chicken-and-egg deadlock where the reconciler
        # (inside OpsCenter) cannot start itself. Reads the last-known
        # artifact hash from the env file and calls start_vm_for_version.
        Fusebox.OpsCenterWatchdog,

        # B-982: host-side attestation that each local VM's app is answering,
        # measured directly on the fc-bridge. Started BEFORE the pump so the
        # first heartbeat can already carry a reading. Its own process on
        # purpose — a hung probe must never stall the liveness pump.
        Fusebox.AppLivenessProbe,

        # Post heartbeats to OpsCenter on behalf of every local VM (until
        # each project ships its own heartbeat sender — see future-arch
        # §2.3 / Phase 1).
        Fusebox.HeartbeatPump,

        # B-434: slow-cadence (60s) host storage facts — zpool / dataset /
        # snapshot / per-mount df — on a SEPARATE message + process from the
        # liveness heartbeat above, so a storage-read fault can't perturb the
        # control-plane liveness signal.
        Fusebox.HostFactsPump,

        # B-087: author be_ops_center from Fusebox cluster ground truth (local
        # + peer VM scan), the single writer of that backend. Keeps both edges
        # symmetric and self-healing without depending on the OpsCenter
        # HAProxyDeriver / heartbeat-sourced observed_ip.
        Fusebox.OpsCenterBackendPump,

        # B-087 (Phase 1): repoint stale tenant backend server addresses to live
        # kernel-truth IPs via the HAProxy Runtime API (no file write, no reload),
        # closing the reaped-IP-during-swap 503 window without fighting the
        # OpsCenter HAProxyDeriver for the snippet files. OFF by default
        # (`:backend_repoint_enabled`); self-gates + skips non-HAProxy hosts.
        Fusebox.BackendRepointer,

        # B-5119: keep <project>.internal in this host's guest resolver pointed
        # at each project's running VMs (unbound control socket via the
        # privileged helper). Self-gates: no socket, no helper → no-op.
        Fusebox.InternalDns,

        # B-087 Phase 2: sole-writer authoring of the tenant backends listed in
        # `:fusebox_authored_backends` (default [] → no-op, ships dark). For each
        # configured slug, re-authors be_<slug> from cluster ground truth so the
        # OpsCenter HAProxyDeriver can stand down for it (the durable single-writer
        # end-state). Per-slug cutover = add the slug to the allowlist in both
        # repos. Self-skips non-HAProxy hosts.
        Fusebox.TenantBackendAuthor,

        # B-617: after a haproxy RESTART the static-edge server-template slots come
        # up empty (a socket-set addr doesn't survive a fresh process, unlike a
        # reload). This watcher detects the restart (uptime went backwards) and
        # refills immediately instead of waiting for the 30 s author tick. No-op
        # off the static edge / off a haproxy host.
        Fusebox.HAProxyRestartWatcher,

        # Clean up orphaned tap devices from VMs that died without proper
        # cleanup. Part of the network migration to the perfect-world stack.
        Fusebox.Hygiene.Pruner,

        # B-631: reconcile the PubSub registry toward /proc kernel truth — reap
        # phantom entries (registry claims a VM with no process) past a dwell so
        # the OpsCenter reconciler sees the real gap. Ships in :shadow (surface,
        # no act) via :registry_reconcile_mode.
        Fusebox.RegistryReconciler,

        # Re-assemble HAProxy config from services.d on startup so static
        # backends (e.g. meilisearch) managed by Ansible are picked up.
        {Task, fn -> Fusebox.HAProxy.assemble_and_reload() end}
      ]
      |> maybe_add_pool()

    opts = [strategy: :one_for_one, name: Fusebox.Supervisor]

    Logger.info("Fusebox starting",
      role: Fusebox.Config.role(),
      cluster: Fusebox.Config.cluster(),
      node: node()
    )

    Supervisor.start_link(children, opts)
  end

  defp maybe_add_pool(children) do
    if Fusebox.Config.pool_enabled?() do
      children ++ [Fusebox.Pool]
    else
      children
    end
  end

  defp parse_ip(ip_string) do
    case :inet.parse_address(String.to_charlist(ip_string)) do
      {:ok, ip_tuple} -> ip_tuple
      {:error, _} -> {127, 0, 0, 1}
    end
  end

  @doc """
  B-097 #7: read the deployed-hash file ONCE at boot and stash it in app
  env as the running version. HeartbeatPump reports this (not a fresh file
  read), so observed_version reflects the release this BEAM actually booted
  with. Missing/blank file → nil (host predates the bare-metal path or was
  only deployed manually); HeartbeatPump skips self-heartbeat.

  Public (path arg) only so tests can exercise the boot-capture against a
  temp file; production calls it parameterless from `start/2`.
  """
  def capture_running_artifact_hash(path \\ @running_hash_file) do
    hash =
      case File.read(path) do
        {:ok, content} ->
          case String.trim(content) do
            "" -> nil
            h -> h
          end

        {:error, _} ->
          nil
      end

    Application.put_env(:fusebox, :running_artifact_hash, hash)
    Logger.info("Fusebox boot: running artifact hash = #{inspect(hash)} (B-097 #7)")
    hash
  end

  defp install_logger_handler do
    case Application.get_env(:fusebox, :logger) do
      nil ->
        :ok

      handlers ->
        for {:handler, name, module, config} <- handlers do
          :logger.add_handler(name, module, %{config: config})
        end
    end
  rescue
    _ -> :ok
  end
end
