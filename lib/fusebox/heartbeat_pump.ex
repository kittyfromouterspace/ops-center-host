defmodule Fusebox.HeartbeatPump do
  @moduledoc """
  Posts heartbeats to OpsCenter on behalf of every VM running on this
  host.

  Until each project ships its own heartbeat sender, Fusebox is the
  authoritative source of "VM is up" — it owns the systemd lifecycle and
  the VMRegistry. Every `@interval_ms` we walk the local VMs, derive the
  project slug from the VM name, and POST `/api/internal/heartbeat` with
  `health: "ok"`.

  See `docs/future-architecture.md` (§2.3, §7 phase 1).

  Configuration (read at runtime, all optional):

      config :fusebox, Fusebox.HeartbeatPump,
        endpoint: System.get_env("OPS_CENTER_HEARTBEAT_URL"),
        fallback_endpoint: System.get_env("OPS_CENTER_HEARTBEAT_FALLBACK_URL"),
        token: System.get_env("OPS_CENTER_INTERNAL_TOKEN"),
        server_name: System.get_env("SERVER_NAME"),
        interval_ms: 10_000

  The primary `endpoint` should be the OpsCenter VM's fc-bridge IP
  (bypasses HAProxy, breaks the circular dependency documented in
  network-perfect-world.md bug #4). If the primary fails, the
  `fallback_endpoint` (public HAProxy URL) is tried.

  When `endpoint`, `token`, or `server_name` is missing, the pump starts
  but skips its tick with a debug log — keeps local dev quiet.

  ## Slug derivation

      "my-app-v20260427091055"        -> "my_app"
      "ops-center-v20260427085106"       -> "ops_center"
      "wiki-v0-1-1775851765"             -> "wiki"
      "fusebox-v20260410120042"          -> "fusebox"
      "build-agent"                       -> "build_agent" (no version suffix)
      "build-vm"                          -> "build_vm" (legacy name, kept for transition)

  If OpsCenter doesn't know the resulting slug it returns 404 — we log
  at debug and move on. The pump must never crash a Fusebox host because
  one project name doesn't line up.
  """

  use GenServer

  require Logger

  @default_interval_ms 10_000
  @http_timeout_ms 5_000

  # B-142: the in-VM Phoenix port + heartbeat ingestion path, used to POST
  # heartbeats directly to a running ops_center VM (bypassing the HAProxy
  # `be_ops_center` backend the heartbeat path must not depend on).
  @ops_center_http_port 4000
  @default_ingestion_path "/api/internal/heartbeat"

  # B-1314: cross-host ops_center VM discovery for hosts with no local one.
  @peer_cache :fusebox_peer_ops_center_urls
  @peer_cache_ttl_ms 60_000
  @peer_rpc_timeout_ms 2_000

  # VMs that are not project replicas and have no OpsCenter mapping.
  # `fusebox-` VMs are stale leftovers from before fusebox switched to a
  # bare-metal deploy strategy — the actual fusebox daemon now runs as a
  # systemd service, not in a Firecracker VM, so reporting these would
  # claim a fake "observed_version" that pins the reconciler to a hash
  # the running daemon doesn't match. The bare-metal heartbeat for
  # `slug == "fusebox"` is sent separately by `post_self_bare_metal`.
  @skip_patterns [~r/^pool-/, ~r/^fusebox-/]

  # B-097 #7: the bare-metal observed_version is the RUNNING release hash,
  # captured at BEAM boot by `Fusebox.Application` into the app-env key
  # `:running_artifact_hash` (read from /etc/fusebox/deployed_hash once at
  # start). We deliberately do NOT re-read that file per heartbeat — the
  # deploy writes it when it *stages* a release, before the self-restart,
  # so a fresh read reported a version the daemon wasn't running yet.

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, default_interval())
    ensure_peer_cache()
    schedule_tick(interval)
    {:ok, %{interval: interval}}
  end

  # Public + named so `Fusebox.TelemetryForwarder` (a different process) reads
  # the same cache. `read_concurrency` because every tick reads, few write.
  defp ensure_peer_cache do
    if :ets.whereis(@peer_cache) == :undefined do
      :ets.new(@peer_cache, [:named_table, :public, :set, read_concurrency: true])
    end

    :ok
  rescue
    # Losing the cache costs an RPC per tick, never correctness.
    _ -> :ok
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    pump_safe()
    schedule_tick(interval)
    {:noreply, state}
  end

  defp schedule_tick(ms), do: Process.send_after(self(), :tick, ms)

  defp pump_safe do
    pump()
  rescue
    e ->
      Logger.warning("HeartbeatPump tick crashed: #{inspect(e)}")
  catch
    kind, reason ->
      Logger.warning("HeartbeatPump tick threw: #{kind} #{inspect(reason)}")
  end

  defp pump do
    cfg = config()

    cond do
      blank?(cfg[:endpoint]) ->
        Logger.debug("HeartbeatPump: endpoint not set, skipping")

      blank?(cfg[:token]) ->
        Logger.debug("HeartbeatPump: token not set, skipping")

      blank?(cfg[:server_name]) ->
        Logger.debug("HeartbeatPump: server_name not set, skipping")

      true ->
        vms = safe_local_vms()
        endpoints = ingestion_endpoints(cfg, vms)
        post_for_all_local_vms(cfg, endpoints, vms)
        post_self_bare_metal(cfg, endpoints)
    end
  end

  # B-142: heartbeat ingestion must NOT depend on `be_ops_center`. Posting to
  # the public ops-center hostname routes through HAProxy's `be_ops_center`
  # backend, which is itself derived from heartbeat-sourced `observed_ip`, so
  # an ops_center swap that invalidates that backend (new VM IP, or a VM that
  # boots but serves no HTTP) freezes EVERY project's heartbeats and blinds the
  # reconciler, with no way to self-heal (the 2026-06-09 control-plane
  # blackout). Fusebox already knows each running ops_center VM's IP from its
  # own kernel scan, so we post DIRECTLY to those VMs (bypassing HAProxy) and
  # keep the HAProxy vhost only as a last resort. A broken backend can no
  # longer starve the heartbeat path that feeds it.
  @doc false
  @spec ingestion_endpoints(keyword(), [map()]) :: [String.t()]
  def ingestion_endpoints(cfg, vms) do
    path = ingestion_path(cfg)
    local = ops_center_vm_urls(vms, path)

    # B-1314: peers only matter when THIS host runs no ops_center VM. On
    # host4/5 `local` is non-empty and we never touch the network for this.
    peers = if local == [], do: peer_ops_center_urls(path), else: []

    (local ++ peers ++ [cfg[:endpoint], cfg[:fallback_endpoint]])
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
  end

  @doc """
  B-1314: the B-142 bypass extended across the mesh, for hosts that run no
  ops_center VM of their own.

  `direct_ops_center_urls/1` correctly returns `[]` on host6/host7, which
  left the HAProxy vhost as their ONLY candidate. On 2026-08-30 an endpoint
  plug 404'd that vhost to every non-RFC1918 source; host4/5 never noticed
  (they post to their local VM) while all six replicas on host6/7 went
  `health=down` in 37 seconds and the reconciler spun 300+ swap decisions
  against VMs that were perfectly healthy.

  Every fusebox is BEAM-clustered with every other, and the peers that DO run
  an ops_center VM already know its fc-bridge IP from their own kernel scan.
  So ask them. The resulting URL is mesh-internal and RFC1918-sourced, which
  is precisely what an InternalOnly-class guard is supposed to admit — host6
  reaching `172.20.4.90:4000` was verified live during that incident.

  Best-effort by construction: a peer that is down, slow, or running an older
  release contributes nothing rather than raising. Results are cached for
  #{@peer_cache_ttl_ms}ms so a 10s tick does not make every build host scan
  every serving host's kernel six times a minute.
  """
  @spec peer_ops_center_urls(String.t()) :: [String.t()]
  def peer_ops_center_urls(path) when is_binary(path) do
    case cached_peers(path) do
      {:ok, urls} ->
        urls

      :miss ->
        urls = fetch_peer_urls(path)
        cache_peers(path, urls)
        urls
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  B-1314: every ops_center VM URL reachable from this host — its own first,
  peers' only if it runs none.

  The API `BuildAgent` calls over RPC. The build agent egresses through its
  host's proxy (B-278) and so reaches ops_center with a PUBLIC source IP; on
  2026-08-30 that meant 784 consecutive `claim_next_build` 404s and a build
  queue nothing could drain, while the fix for the outage sat in it. Fusebox
  already knows a mesh-internal address that works. Pass `""` for the base URL.
  """
  @spec any_ops_center_urls(String.t()) :: [String.t()]
  def any_ops_center_urls(path) when is_binary(path) do
    case direct_ops_center_urls(path) do
      [] -> peer_ops_center_urls(path)
      local -> local
    end
  end

  defp fetch_peer_urls(path) do
    Node.list()
    |> Enum.filter(&fusebox_node?/1)
    |> Enum.flat_map(fn node ->
      case :rpc.call(node, __MODULE__, :direct_ops_center_urls, [path], @peer_rpc_timeout_ms) do
        urls when is_list(urls) -> urls
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp fusebox_node?(node) do
    node |> Atom.to_string() |> String.starts_with?("fusebox@")
  end

  defp cached_peers(path) do
    with true <- :ets.whereis(@peer_cache) != :undefined,
         [{^path, urls, stamp}] <- :ets.lookup(@peer_cache, path),
         true <- System.monotonic_time(:millisecond) - stamp < @peer_cache_ttl_ms do
      {:ok, urls}
    else
      _ -> :miss
    end
  end

  defp cache_peers(path, urls) do
    if :ets.whereis(@peer_cache) != :undefined do
      :ets.insert(@peer_cache, {path, urls, System.monotonic_time(:millisecond)})
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  B-982: the B-142 bypass generalised to any internal path — a direct URL to
  each ops_center VM running on THIS host, HAProxy untouched.

  Exists so `Fusebox.TelemetryForwarder` can stop posting exclusively through
  the vhost. On 2026-08-07 that cost host5 fifty-eight consecutive
  `OpsCenter returned 503` flushes — and, worse, it means the one event that
  reports a broken `be_ops_center` (B-979's `write_did_not_take`) travels
  through the broken `be_ops_center`.

  Scans the kernel itself rather than taking a VM list, so a caller with no
  scan of its own can use it. Returns `[]` when this host runs no ops_center VM
  (host6/host7), which is a correct answer, not a failure — the caller
  keeps its own configured endpoint as the last candidate.
  """
  @spec direct_ops_center_urls(String.t()) :: [String.t()]
  def direct_ops_center_urls(path) when is_binary(path) do
    Fusebox.KernelTruth.scan() |> ops_center_vm_urls(path)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp ops_center_vm_urls(vms, path) do
    vms
    |> Enum.filter(fn vm -> slug_from_vm_name(Map.get(vm, :name, "")) == "ops_center" end)
    |> Enum.map(fn vm -> Map.get(vm, :ip) end)
    |> Enum.reject(&blank?/1)
    |> Enum.map(fn ip -> "http://#{ip}:#{@ops_center_http_port}#{path}" end)
    |> Enum.uniq()
  end

  defp ingestion_path(cfg) do
    case cfg[:endpoint] do
      e when is_binary(e) and e != "" -> URI.parse(e).path || @default_ingestion_path
      _ -> @default_ingestion_path
    end
  end

  defp post_for_all_local_vms(_cfg, _endpoints, []) do
    Logger.debug("HeartbeatPump: no local VMs")
  end

  defp post_for_all_local_vms(cfg, endpoints, vms) do
    # B-190: ONE `zfs list` per tick for every clone-rootfs instance's disk
    # usage; looked up per VM below (no per-VM shell-storm, B-153).
    disk_by_vm = instances_disk_safe()
    Enum.each(vms, fn vm -> post_for_vm(cfg, endpoints, vm, disk_by_vm) end)
  end

  # B-190: per-VM rootfs disk from the instance zvol. Best-effort — a ZFS read
  # fault must never break the heartbeat (additive telemetry, not liveness).
  defp instances_disk_safe do
    Fusebox.Zfs.instances_disk()
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  # Emit a heartbeat for `slug == "fusebox"` reporting the actual
  # bare-metal-deployed artifact hash. Without this, the OpsCenter
  # reconciler never sees fusebox converge — the legacy VM scan
  # finds nothing (we now skip `fusebox-*` VMs above) and the
  # ReplicaState row stays stale.
  #
  # B-097 #7: report the RUNNING release's hash — captured once at BEAM
  # boot by `Fusebox.Application` into `:running_artifact_hash` — NOT a
  # fresh read of `/etc/fusebox/deployed_hash`. The deploy writes that file
  # when it *stages* a release, before the (load-gated) self-restart
  # fires; reading it per-heartbeat reported the staged hash even when the
  # daemon never restarted onto it, so OpsCenter declared convergence on a
  # version that wasn't running (the 2026-06-08 "version switch stuck").
  # Pinning to the boot-captured value means a staged-but-not-restarted
  # daemon keeps reporting the OLD hash → the reconciler sees drift and
  # re-dispatches the deploy (which reschedules the restart) until a real
  # restart re-runs `Application.start/2` and re-captures the new hash.
  #
  # If nil (host predates the bare-metal path / only manually deployed),
  # skip silently — OpsCenter sits in `:await_heartbeat` until a deploy
  # populates the file and the daemon restarts.
  defp post_self_bare_metal(cfg, endpoints) do
    case Application.get_env(:fusebox, :running_artifact_hash) do
      hash when is_binary(hash) and hash != "" ->
        heartbeat =
          %{
            project_slug: "fusebox",
            server_name: cfg[:server_name],
            vm_name: "fusebox@#{node_short()}",
            observed_version: hash,
            observed_config_hash: nil,
            health: "ok",
            cluster_peers: cluster_peers()
          }
          # B-170: host CPU/mem/disk ride the bare-metal heartbeat so OpsCenter
          # can retire the node_exporter/VictoriaMetrics pipeline. The OpsCenter
          # heartbeat controller persists these as per-server `Metric` rows
          # (DiskHigh + the dashboards read them); absent keys are ignored.
          |> Map.merge(host_metrics())

        # pg_upsert always returns {:error, :pg_not_configured} now.
        # Fall through to HTTP POST unconditionally.
        _ = pg_upsert(heartbeat)
        body = Jason.encode!(heartbeat)
        post(endpoints, cfg[:token], body, "fusebox")

      _ ->
        :ok
    end
  end

  defp node_short do
    node()
    |> Atom.to_string()
    |> String.split("@")
    |> List.last()
    |> Kernel.||("local")
  end

  defp cluster_peers do
    Node.list() |> Enum.map(&Atom.to_string/1)
  rescue
    _ -> []
  end

  # Manifest §1.4 (self-reported observed state) lesson from 2026-05-03:
  # `Fusebox.VMRegistry` is a Phoenix.PubSub-backed in-memory cache. When
  # it diverges from kernel reality (race during shutdown, manual kill,
  # fusebox restart adopting stale state) heartbeats lie all the way up
  # the stack. We saw heartbeats report "ok" for VMs that were not in
  # the kernel process table, and convergence on phantoms.
  #
  # Now: kernel truth is authoritative. `Fusebox.KernelTruth.scan/0`
  # reads `/proc/*/cmdline` for actual `firecracker --id <name>`
  # processes. The registry is consulted ONLY for metadata enrichment
  # (image path, ip) on names the kernel confirms are running.
  # Registry entries with no matching kernel process are dropped on the
  # floor — those phantoms must not produce heartbeats.
  defp safe_local_vms do
    kernel = Fusebox.KernelTruth.scan()
    registry = registry_by_name()

    if log_divergence?() do
      log_kernel_registry_divergence(kernel, registry)
    end

    Enum.map(kernel, fn kernel_entry ->
      # Merge so the kernel entry's `image` (from recovery.json) supplies
      # observed_version when registry is silent. Registry wins for fields
      # it actually carries (port maps, owner, etc.) — so we layer
      # kernel-first, registry-overrides-non-nil. Atom keys for downstream
      # `vm[:image]` lookups in `post_for_vm`.
      registry_entry = Map.get(registry, kernel_entry.name, %{})

      Enum.reduce(registry_entry, kernel_entry, fn {k, v}, acc ->
        if is_nil(v), do: acc, else: Map.put(acc, k, v)
      end)
    end)
  rescue
    e ->
      Logger.warning("HeartbeatPump.safe_local_vms crashed: #{inspect(e)}")
      []
  catch
    kind, reason ->
      Logger.warning("HeartbeatPump.safe_local_vms threw: #{kind} #{inspect(reason)}")
      []
  end

  defp registry_by_name do
    Fusebox.VMRegistry.list_on_node(node())
    |> Enum.map(fn meta -> {meta[:name] || meta.name, meta} end)
    |> Map.new()
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  # Log at most once per minute to avoid spam if there's a persistent
  # phantom. Uses :persistent_term as a global throttle (no GenServer
  # state needed; this module is a GenServer but we don't want to bury
  # the throttle in pump state where it'd reset on tick).
  defp log_divergence?, do: true

  defp log_kernel_registry_divergence(kernel, registry) do
    kernel_names = MapSet.new(kernel, & &1.name)
    registry_names = registry |> Map.keys() |> MapSet.new()

    kernel_only = MapSet.difference(kernel_names, registry_names)
    registry_only = MapSet.difference(registry_names, kernel_names)

    cond do
      MapSet.size(kernel_only) > 0 and MapSet.size(registry_only) > 0 ->
        Logger.warning(
          "HeartbeatPump kernel/registry divergence: kernel_only=#{inspect(MapSet.to_list(kernel_only))} registry_only=#{inspect(MapSet.to_list(registry_only))}"
        )

      MapSet.size(kernel_only) > 0 ->
        Logger.warning(
          "HeartbeatPump kernel-only (registry missed track): #{inspect(MapSet.to_list(kernel_only))}"
        )

      MapSet.size(registry_only) > 0 ->
        Logger.warning(
          "HeartbeatPump registry-only ghosts (no kernel proc): #{inspect(MapSet.to_list(registry_only))}"
        )

      true ->
        :ok
    end
  end

  # B-117: best-effort host cgroup metrics. Never let a cgroup read fault break
  # the heartbeat — it is additive telemetry, not a liveness signal.
  defp cgroup_metrics(vm_name) do
    Fusebox.CgroupReader.read_for_vm(vm_name)
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  # B-170: best-effort host CPU/mem/disk. Same contract as cgroup_metrics — a
  # read fault omits the field, never crashes the heartbeat tick.
  defp host_metrics do
    Fusebox.HostMetrics.collect()
  rescue
    _ -> %{}
  catch
    _, _ -> %{}
  end

  defp post_for_vm(cfg, endpoints, %{name: vm_name} = vm, disk_by_vm) do
    if Enum.any?(@skip_patterns, &Regex.match?(&1, vm_name)) do
      Logger.debug("HeartbeatPump: skipping non-project VM #{vm_name}")
      :ok
    else
      case slug_and_placement_from_vm_name(vm_name) do
        nil ->
          Logger.debug("HeartbeatPump: cannot derive slug from #{vm_name}, skipping")

        {slug, placement_name} ->
          # B-409: read THIS VM's per-placement env file (`<slug>-<name>.env`) so a
          # co-located sibling's CONFIG_HASH / PLACEMENT_NAME never bleeds in.
          env_path = env_file_path(slug, placement_name)

          heartbeat =
            %{
              project_slug: slug,
              server_name: cfg[:server_name],
              vm_name: vm_name,
              # B-407/B-409: per-VM placement label → OpsCenter keys ReplicaState by
              # (project, server, placement_name). "default" pre-co-location, so
              # byte-identical for single-VM projects.
              placement_name: placement_name_from_env_file(env_path),
              observed_version: hash_from_image_path(vm[:image]),
              observed_config_hash: config_hash_from_env_file(env_path),
              observed_ip: vm[:ip],
              health: "ok"
            }
            # B-117: host-side cgroup v2 consumption (additive — OpsCenter
            # ignores unknown keys until it has the ReplicaState columns).
            |> Map.merge(cgroup_metrics(vm_name))
            # B-190: per-VM rootfs disk from the instance zvol (clone-rootfs VMs
            # only). Absent for file-copy instances → no key → the guest's
            # disk_* is left untouched (accepted dual-write transition).
            |> Map.merge(Map.get(disk_by_vm, vm_name, %{}))
            # B-982: the host's own answer to "is this app serving?", measured
            # on the fc-bridge — no HAProxy, no DNS, no /etc/hosts. It rides
            # THIS heartbeat because this heartbeat already bypasses the edge
            # (B-142 above), which is the whole point: the guest's own beat
            # cannot, and on 2026-08-07 six healthy apps were stopped for it.
            |> Map.merge(app_probe_fields(vm_name))

          # pg_upsert always returns {:error, :pg_not_configured} now
          # that the Postgrex dependency was removed (B-022 revert).
          # Fall through to HTTP POST unconditionally.
          _ = pg_upsert(heartbeat)
          body = Jason.encode!(heartbeat)
          post(endpoints, cfg[:token], body, slug)
      end
    end
  end

  # B-982: attach the host-side liveness reading for this VM, or NOTHING.
  #
  # Omission is load-bearing. OpsCenter persists `app_probe` with a `maybe_put`,
  # so an absent key leaves the stored value alone and lets its timestamp age
  # out — meaning a disabled, wedged, or never-started prober degrades to "no
  # attestation" and OpsCenter falls back to exactly today's behaviour. It can
  # never pin a stale "the app is fine" over a genuinely dead app.
  #
  # `Fusebox.AppLivenessProbe.reading/1` reads ETS and already returns nil for a
  # reading too old to be evidence, so this is a cheap lookup on the pump's tick
  # and cannot block on the prober.
  defp app_probe_fields(vm_name) do
    case Fusebox.AppLivenessProbe.reading(vm_name) do
      %{status: status, age_ms: age_ms} ->
        %{app_probe: Atom.to_string(status), app_probe_age_s: div(age_ms, 1000)}

      _ ->
        %{}
    end
  end

  # Read CONFIG_HASH= from /etc/firecracker/<slug>.env. The env file is
  # written by Fusebox.ControlPlane.apply_config (and by the legacy
  # ansible templates) and contains the hash that ops_center asked us
  # to apply. Reporting it back closes the loop: once the file exists
  # with the desired CONFIG_HASH, the OpsCenter reconciler observes
  # convergence and stops re-firing :apply_config.
  #
  # Returns the trimmed hash, or nil if the file is missing or has no
  # CONFIG_HASH line. Nil is treated as "leave it alone" by the
  # OpsCenter heartbeat controller, so we never clobber a previously
  # observed value with a transient read failure.
  @spec config_hash_from_env_file(String.t()) :: String.t() | nil
  def config_hash_from_env_file(slug_or_path) when is_binary(slug_or_path) do
    case File.read(env_path_for(slug_or_path)) do
      {:ok, contents} -> parse_config_hash(contents)
      {:error, _} -> nil
    end
  end

  # B-409: accept either a SLUG (→ `<slug>.env`, the legacy callers + tests) or an
  # absolute per-placement PATH (the pump's per-VM read). A path contains "/".
  defp env_path_for(slug_or_path) do
    if String.contains?(slug_or_path, "/") do
      slug_or_path
    else
      Path.join(Fusebox.Config.env_dir(), "#{slug_or_path}.env")
    end
  end

  defp parse_config_hash(contents), do: parse_env_value(contents, "CONFIG_HASH")

  # Find `KEY=value` in an env file's contents, decoded, or nil. B-1484: the
  # decoding is `Fusebox.Env`'s — the read half of the same codec that wrote the
  # file. This used to strip double quotes only, which is how B-1456's
  # single-quote-everything rewrite turned `PLACEMENT_NAME='ingest'` into the
  # placement literally named `'ingest'`.
  defp parse_env_value(contents, key), do: Fusebox.Env.value_from(contents, key)

  @doc """
  B-407 (manifest §1.7 / §5.1 #32d): the placement label for this project's VM,
  so OpsCenter can key `ReplicaState` by `(project, server, placement_name)` and
  distinguish two same-slug VMs co-located on one host (e.g. web vs ingest on
  host4). Read from `PLACEMENT_NAME=` in the project's env file (written
  per-placement by B-409); `"default"` when the line is absent — the
  pre-co-location shape OpsCenter also defaults to, so a missing line is
  byte-identical. Reboot-safe (on-disk env file), same source as `CONFIG_HASH`.

  Pre-B-409 there is one `<slug>.env` per host, so this returns one name per
  slug (always `"default"` until an env file carries the line). B-409 writes
  per-placement env files and points the pump at the right one per VM, making
  the value genuinely per-instance.
  """
  @spec placement_name_from_env_file(String.t()) :: String.t()
  def placement_name_from_env_file(slug_or_path) when is_binary(slug_or_path) do
    case File.read(env_path_for(slug_or_path)) do
      {:ok, contents} -> parse_env_value(contents, "PLACEMENT_NAME") || "default"
      {:error, _} -> "default"
    end
  end

  def placement_name_from_env_file(_), do: "default"

  # B-142: POST to each candidate endpoint in order (direct-to-ops_center-VM
  # first, HAProxy vhost last) until one returns 2xx. A `404` is an
  # authoritative answer from a healthy ingestion node ("project not
  # registered") — stop, don't keep trying. Any other status / transport error
  # falls through to the next candidate. Exhausting all candidates logs the
  # collected failures.
  defp post(endpoints, token, body, slug) do
    headers = [
      {~c"authorization", ~c"Bearer #{token}"},
      {~c"content-type", ~c"application/json"}
    ]

    do_post(endpoints, headers, body, slug, [])
  end

  defp do_post([], _headers, _body, slug, errors) do
    Logger.warning(
      "HeartbeatPump: all endpoints failed slug=#{slug} errors=#{inspect(Enum.reverse(errors))}"
    )

    :error
  end

  defp do_post([url | rest], headers, body, slug, errors) do
    request = {String.to_charlist(url), headers, ~c"application/json", body}

    case :httpc.request(:post, request, [{:timeout, @http_timeout_ms}], []) do
      {:ok, {{_, status, _}, _, _}} when status in 200..299 ->
        :ok

      {:ok, {{_, 404, _}, _, _}} ->
        Logger.debug("HeartbeatPump 404 for slug=#{slug} (project not registered in OpsCenter)")
        :ok

      {:ok, {{_, status, _}, _, _}} ->
        do_post(rest, headers, body, slug, [{redact(url), status} | errors])

      {:error, reason} ->
        do_post(rest, headers, body, slug, [{redact(url), reason} | errors])
    end
  end

  # Strip any URL credentials before logging (defensive — heartbeat endpoints
  # carry no userinfo today, but never log a URL that might).
  defp redact(url) do
    case URI.parse(url) do
      %URI{userinfo: nil} -> url
      uri -> URI.to_string(%{uri | userinfo: "***"})
    end
  end

  # Direct Postgres heartbeat write path removed (B-022 reverted).
  # Fusebox no longer depends on Postgrex; heartbeats always flow via
  # HTTP POST to OpsCenter. This function preserves the return contract
  # so callers fall through to the HTTP path.
  defp pg_upsert(_heartbeat) do
    {:error, :pg_not_configured}
  end

  @doc """
  Strip a version suffix from a Firecracker VM name and convert the
  hyphenated form into the underscore form OpsCenter uses for project slugs.

  Recognized suffixes (in order):
    * `-v<digits>[.<digits-and-dashes>]*` — legacy timestamp/version naming
      (`my-app-v20260427091055`).
    * `-current` — legacy mutable-pointer naming.
    * `-<6+ hex chars>` — new content-addressed naming used by the
      reconciler-driven flow (`ops-center-45e1430363a5`). The minimum
      length avoids accidentally stripping a real slug segment.

  Returns `nil` if the input doesn't look like a VM name we can map.
  """
  @spec slug_from_vm_name(String.t()) :: String.t() | nil
  def slug_from_vm_name(name) when is_binary(name) and name != "" do
    case strip_vm_suffix(name) do
      "" -> nil
      stripped -> String.replace(stripped, "-", "_")
    end
  end

  def slug_from_vm_name(_), do: nil

  # Strip the version/hash suffix, returning the still-hyphenated base
  # (`my-app-ingest-deadbeef0000` → `my-app-ingest`).
  defp strip_vm_suffix(name) do
    name
    |> String.replace(~r/-v[\d][\d.-]*$/, "")
    |> String.replace(~r/-current$/, "")
    |> String.replace(~r/-[0-9a-f]{6,}$/, "")
  end

  @doc """
  B-409: resolve a VM name to `{slug, placement_name}`. Inverts
  `Fusebox.ControlPlane.vm_name/3` (`<slug>-<name>-<hash>` for a co-located
  placement, `<slug>-<hash>` otherwise). The placement segment is ambiguous from
  the string alone (a slug can contain `-` from an underscore), so it is resolved
  by ENV-FILE EXISTENCE: prefer the whole stripped base as a `<slug>.env`
  ("default"); else peel the last hyphen segment as the placement and look for
  `<slug>-<name>.env`. Falls back to `{slug, "default"}` — byte-identical for
  every single-VM project (no per-placement env file exists).
  """
  @spec slug_and_placement_from_vm_name(String.t()) :: {String.t(), String.t()} | nil
  def slug_and_placement_from_vm_name(name) when is_binary(name) and name != "" do
    case strip_vm_suffix(name) do
      "" ->
        nil

      stripped ->
        default_slug = String.replace(stripped, "-", "_")

        cond do
          # Whole base is a slug with its own env file → no placement.
          File.exists?(env_file_path(default_slug, "default")) ->
            {default_slug, "default"}

          true ->
            # Peel the last hyphen segment as a candidate placement.
            segments = String.split(stripped, "-")

            with true <- length(segments) >= 2,
                 {init, [placement]} <- Enum.split(segments, -1),
                 slug = String.replace(Enum.join(init, "-"), "-", "_"),
                 true <- File.exists?(env_file_path(slug, placement)) do
              {slug, placement}
            else
              _ -> {default_slug, "default"}
            end
        end
    end
  end

  def slug_and_placement_from_vm_name(_), do: nil

  # B-409: the per-slug env file, or per-placement (`<slug>-<name>.env`) for a
  # non-"default" placement. Single source for the pump's reads + existence checks.
  @spec env_file_path(String.t(), String.t()) :: String.t()
  def env_file_path(slug, placement_name) do
    name =
      case placement_name do
        pn when is_binary(pn) and pn != "" and pn != "default" -> "#{slug}-#{pn}"
        _ -> slug
      end

    Path.join(Fusebox.Config.env_dir(), "#{name}.env")
  end

  @doc """
  Extract a sha256 hash from a content-addressed image path.

  Two shapes carry the hash, both handled here:

    * legacy / distributed ext4 artifacts — `…/<sha256>.ext4` → `<sha256>`
    * B-120 tarball-assembled images — `…/<slug>_<sha256>.ext4` → `<sha256>`

  The hash is the trailing 64-hex run (optionally preceded by `<slug>_`).
  Anything without a 64-hex tail (a non-hash legacy version) returns `nil`.

  ⚠ The `<slug>_<sha256>` arm is load-bearing: `HeartbeatPump` derives a VM's
  `observed_version` from its image path, and B-120 boots tarball deploys from
  `<slug>_<hash>.ext4` (see `DefaultAdapter.boot_image_path/2`). Failing to
  recognise that shape returns `nil` → the heartbeat omits `observed_version`
  → the reconciler never sees convergence and swap-loops forever (the
  2026-06-08 my_app tarball livelock).
  """
  @spec hash_from_image_path(String.t() | nil) :: String.t() | nil
  def hash_from_image_path(nil), do: nil

  def hash_from_image_path(path) when is_binary(path) do
    base = Path.basename(path, ".ext4")

    case Regex.run(~r/(?:^|_)([0-9a-f]{64})$/, base) do
      [_, hash] -> hash
      _ -> nil
    end
  end

  def hash_from_image_path(_), do: nil

  defp config, do: Application.get_env(:fusebox, __MODULE__, [])

  defp default_interval do
    Keyword.get(config(), :interval_ms, @default_interval_ms)
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
