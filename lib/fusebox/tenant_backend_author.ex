defmodule Fusebox.TenantBackendAuthor do
  @moduledoc """
  B-087 Phase 2: make Fusebox the SOLE writer of the tenant backends listed in
  `:fusebox_authored_backends` (config, default `[]`).

  For each configured slug this re-authors `be_<slug>` from cluster ground truth
  (`Fusebox.HAProxy.register_tenant_cluster/1`) every 30 s and on VM start/reap,
  so the backend self-heals from kernel truth (local + peer VM scan) with no
  dependency on the OpsCenter `HAProxyDeriver` — which excludes the *same* set
  (its `syncable?/1` reads the same allowlist). Exactly one writer per backend, so
  none of the dual-writer flip-flop that made a runtime-only self-heal necessary
  in Phase 1 (`Fusebox.BackendRepointer`).

  **Empty allowlist ⇒ no-op**, so this ships dark. A per-slug cutover is a config
  flip in BOTH repos: add the slug to `:fusebox_authored_backends` and deploy
  fusebox first (fusebox starts authoring `be_<slug>` from the deriver's
  last-published routing), then ops_center (the deriver stops). `register_tenant_
  cluster/1` no-ops until routing is established, so ordering can't blank a
  backend. Build hosts (no `/etc/haproxy`) self-skip.

  Crash-safe per tick; the underlying `register_service/1` is idempotent +
  validate-before-reload, so a no-change re-author is a wire no-op.
  """

  use GenServer

  require Logger

  @interval_ms :timer.seconds(30)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @interval_ms)
    schedule(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    author_all_safe()
    schedule(interval)
    {:noreply, state}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  @doc """
  Re-author every configured tenant backend now. Called by the periodic tick.
  No-op on non-HAProxy hosts and when the allowlist is empty.
  """
  @spec author_all() :: :ok
  def author_all do
    if haproxy_host?() do
      Enum.each(authored_backends(), &author_one/1)
    end

    :ok
  end

  @doc """
  Re-author one slug if it is in the authored set — the VM start/reap hook, so
  a swap repoints the local `be_<slug>` from kernel truth immediately rather than
  at the next 30 s tick. No-op otherwise.
  """
  @spec maybe_author(String.t()) :: :ok
  def maybe_author(slug) when is_binary(slug) do
    if haproxy_host?() and slug in authored_backends() do
      author_one(slug)
    end

    :ok
  end

  @doc false
  @spec authored_backends() :: [String.t()]
  def authored_backends do
    Application.get_env(:fusebox, :fusebox_authored_backends, [])
  end

  # The tenant web port (server-template slots + register_tenant_cluster both
  # target :4000; see haproxy_tenant_port in the ops_center haproxy role, B-602).
  @tenant_port 4000

  defp author_one(slug) do
    if static_edge?() do
      sync_slots_one(slug)
    else
      author_file_one(slug)
    end
  end

  # Legacy path: fusebox writes the per-tenant snippet + reloads (register_service).
  defp author_file_one(slug) do
    case Fusebox.HAProxy.register_tenant_cluster(slug) do
      :ok ->
        verify_authored(slug)

      {:error, reason} ->
        Logger.warning("TenantBackendAuthor: register #{slug} failed #{inspect(reason)}")
    end
  end

  # B-634: VERIFY the author took. `register_tenant_cluster` returning :ok only
  # means the snippet was written and `systemctl reload` returned — NOT that the
  # running HAProxy now points at a live VM. On 2026-07-15 a reload returned :ok
  # but did not take during concurrent fusebox self-deploy churn; be_my_app kept
  # its reaped IPs → L4CON → ~10 min myapp.com 503 while the app was healthy at
  # the new IPs, and nothing re-checked. Manifest §2.12 makes this a contract: a
  # converge whose return is :ok but which did not take (verified against the
  # re-observed truth) must escalate — it must never silently report success.
  #
  # Divergence signal is the exact 503 condition: live web VMs exist for the slug
  # but NO loaded (non-maint) server points at any of them. This does NOT false-fire
  # during a legitimate make-before-break swap — there the old IP is still a live
  # VM (kernel truth), so the intersection is non-empty. Gated by
  # :tenant_backend_verify_mode (default :shadow → observe-only).
  @verify_max_attempts 3

  defp verify_authored(slug, attempt \\ 1) do
    %{ips: cluster, complete?: complete?} = Fusebox.BackendRepointer.cluster_web_ips_scan()
    running = cluster |> Map.get(slug, []) |> MapSet.new()
    loaded = loaded_server_addrs("be_#{slug}")

    case live_vm_status(loaded, running, complete?) do
      :ok ->
        :ok

      :indeterminate ->
        # Couldn't observe reliably (incomplete peer scan or unreadable socket) —
        # don't act on partial info; the next tick re-checks. Mirrors sync_slots'
        # peer-RPC-failure preservation.
        :ok

      :stale ->
        loaded_l = MapSet.to_list(loaded)
        running_l = MapSet.to_list(running)

        :telemetry.execute(
          [:fusebox, :tenant_backend, :verify_diverged],
          %{attempt: attempt},
          %{slug: slug, loaded: loaded_l, running: running_l}
        )

        cond do
          verify_mode() != :authoritative ->
            Logger.warning(
              "TenantBackendAuthor: be_#{slug} points at NO live VM after author " <>
                "(shadow) loaded=#{inspect(loaded_l)} running=#{inspect(running_l)}"
            )

            :ok

          attempt < @verify_max_attempts ->
            Logger.warning(
              "TenantBackendAuthor: be_#{slug} reload did not take (attempt #{attempt}) " <>
                "loaded=#{inspect(loaded_l)} running=#{inspect(running_l)} — re-authoring"
            )

            _ = Fusebox.HAProxy.register_tenant_cluster(slug)
            verify_authored(slug, attempt + 1)

          true ->
            Logger.error(
              "TenantBackendAuthor: be_#{slug} STILL points at no live VM after " <>
                "#{@verify_max_attempts} attempts loaded=#{inspect(loaded_l)} running=#{inspect(running_l)}"
            )

            :telemetry.execute(
              [:fusebox, :tenant_backend, :verify_failed],
              %{attempts: attempt},
              %{slug: slug}
            )

            {:error, :verify_failed}
        end
    end
  end

  # Non-maint loaded server addresses for a backend, or `:error` if unreadable.
  defp loaded_server_addrs(backend) do
    case Fusebox.HAProxyRuntime.list_servers(backend) do
      {:ok, servers} -> for s <- servers, s.state != :maint, into: MapSet.new(), do: s.addr
      {:error, _} -> :error
    end
  end

  @doc false
  # Pure divergence check (public for tests). Given the loaded non-maint server
  # addrs, the running kernel-truth web IPs for the slug, and whether the cluster
  # scan was complete:
  #   :ok            — HAProxy points at ≥1 live VM, OR there is no live VM to serve
  #   :indeterminate — couldn't observe reliably (incomplete scan / socket error)
  #   :stale         — live VMs exist but HAProxy points at NONE of them (the 503)
  @spec live_vm_status(MapSet.t() | :error, MapSet.t(), boolean()) ::
          :ok | :indeterminate | :stale
  def live_vm_status(loaded, running, complete?) do
    cond do
      MapSet.size(running) == 0 -> :ok
      loaded == :error -> :indeterminate
      not complete? -> :indeterminate
      MapSet.disjoint?(loaded, running) -> :stale
      true -> :ok
    end
  end

  defp verify_mode, do: Application.get_env(:fusebox, :tenant_backend_verify_mode, :shadow)

  # B-603 static edge: drive `be_<slug>`'s server-template slots over the runtime
  # socket to match kernel-truth web VMs — NO file write, NO reload. `plan_slots`
  # is make-before-break + never-drop-last-UP.
  #
  # B-605 pre-activation: peer-RPC-failure PRESERVATION. On an INCOMPLETE cluster
  # scan (a peer fusebox RPC blip → the scan can't see the peer's VMs) we union
  # the desired set with the currently-assigned slot addresses, so a blip can
  # never RELEASE the peer's healthy slots (only ADD new local IPs). A genuinely
  # dead preserved addr is still drained by HAProxy's own health check, and the
  # next COMPLETE tick reconciles it away. Total-scan-failure (empty desired) is
  # still skipped so nothing ever blanks the backend.
  defp sync_slots_one(slug) do
    backend = "be_#{slug}"
    %{ips: cluster, complete?: complete?} = Fusebox.BackendRepointer.cluster_web_ips_scan()

    case Map.get(cluster, slug, []) do
      [] ->
        Logger.warning(
          "TenantBackendAuthor: no web VMs for #{slug} — skipping slot sync (no blank)"
        )

        :ok

      ips ->
        desired = desired_slot_ips(ips, current_slot_addrs(backend), complete?)

        case Fusebox.HAProxyRuntime.sync_slots(backend, desired, @tenant_port) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning("TenantBackendAuthor: sync_slots #{slug} failed #{inspect(reason)}")
        end
    end
  end

  @doc false
  # Pure: the desired slot-IP set for a sync pass. On a COMPLETE cluster scan it
  # is exactly the cluster IPs (so genuinely-gone IPs get released). On an
  # INCOMPLETE scan (peer RPC failed) it unions with the currently-assigned slot
  # addresses so no release happens on partial information. Public for tests.
  @spec desired_slot_ips([String.t()], [String.t()], boolean()) :: [String.t()]
  def desired_slot_ips(cluster_ips, _current_addrs, true), do: cluster_ips

  def desired_slot_ips(cluster_ips, current_addrs, false),
    do: Enum.uniq(cluster_ips ++ current_addrs)

  # Addresses of the currently-ASSIGNED (non-`:maint`) slots in a backend — the
  # membership we preserve across an incomplete scan. `[]` on any socket error.
  defp current_slot_addrs(backend) do
    case Fusebox.HAProxyRuntime.list_servers(backend) do
      {:ok, slots} -> for s <- slots, s.state != :maint, do: s.addr
      _ -> []
    end
  end

  defp static_edge?, do: Application.get_env(:fusebox, :fusebox_static_edge, false)

  defp author_all_safe do
    author_all()
  rescue
    e -> Logger.warning("TenantBackendAuthor: tick crashed #{inspect(e)}")
  catch
    kind, reason -> Logger.warning("TenantBackendAuthor: tick threw #{kind} #{inspect(reason)}")
  end

  defp haproxy_host?, do: File.dir?("/etc/haproxy")
end
