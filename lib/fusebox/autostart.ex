defmodule Fusebox.Autostart do
  @moduledoc """
  Cluster-aware VM autostart on boot.

  When Fusebox starts (e.g., after restart/upgrade), this GenServer recovers
  VMs using multiple strategies in priority order:

  0. **Systemd adoption** — VMs running in systemd scopes survive BEAM
     restarts. `recover_instances/0` discovers active scopes and re-adopts
     them instantly (no VM reboot needed).
  1. **Local recovery** — `recovery.json` files for VMs whose scopes are
     no longer active (e.g., host rebooted). Since B-1705 these are NOT
     fresh-started (that booted empty guests); the marker is released and
     the VM's owner — the reconciler or OpsCenterWatchdog — recreates it.
  2. **Cluster recovery** — query peer's VMRegistry for VMs that were
     running on this node before the restart (off since B-1705, same reason)
  3. **Static config** — `FUSEBOX_AUTOSTART_VMS` env var as last resort

  Phase 0 is the key improvement: on a fusebox upgrade/restart, VMs are
  re-adopted in milliseconds instead of rebooted. Only a full host reboot
  triggers fresh VM starts.

  VMs are started one at a time (rolling) so the cluster stays available
  and resource contention is minimized.
  """
  use GenServer

  require Logger

  @cluster_connect_timeout 30_000
  @cluster_poll_interval 2_000
  @vm_start_delay 2_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Get the current autostart status."
  def status do
    GenServer.call(__MODULE__, :status)
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    # Start recovery after a brief delay to let the supervisor tree settle
    Process.send_after(self(), :begin_recovery, 3_000)

    {:ok,
     %{
       phase: :waiting,
       recovered: [],
       failed: [],
       started_at: System.monotonic_time(:millisecond)
     }}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, Map.take(state, [:phase, :recovered, :failed]), state}
  end

  @impl true
  def handle_info(:begin_recovery, state) do
    Logger.info("Autostart: beginning VM recovery")

    # Phase 1: Local recovery (recovery.json files from graceful shutdown)
    {local_count, local_names} = recover_local()

    # Phase 1.5: Finish interrupted cold starts (B-097 #3). A VM whose boot was
    # interrupted (e.g. fusebox SIGKILLed mid-deploy) left a start_intent marker
    # but no running scope and no recovery.json — phases 0/1 cannot see it.
    # Relaunch it (bounded; explicit-fail past the cap) so it never stays
    # silently absent. This is the loop that kept build_agent down through every
    # restart in the 2026-06-06 storm.
    intent_vms = recover_interrupted_starts(local_names)

    # Phase 2: Cluster recovery (ask peers what was running here)
    started_so_far = local_names ++ Enum.map(intent_vms, & &1.name)
    cluster_vms = recover_from_cluster(started_so_far)

    # Phase 3: Static config (FUSEBOX_AUTOSTART_VMS fallback)
    all_running = started_so_far ++ Enum.map(cluster_vms, & &1.name)
    static_vms = recover_from_config(all_running)

    # Combine intent + cluster + static VMs to start (local already started)
    vms_to_start = intent_vms ++ cluster_vms ++ static_vms

    if vms_to_start == [] do
      Logger.info("Autostart: #{local_count} VM(s) recovered locally, no additional VMs to start")
      {:noreply, %{state | phase: :complete, recovered: local_names}}
    else
      Logger.info(
        "Autostart: #{local_count} local, #{length(intent_vms)} interrupted-resumed, #{length(cluster_vms)} from cluster, #{length(static_vms)} from config — starting #{length(vms_to_start)} VM(s) rolling"
      )

      send(self(), {:start_next, vms_to_start})
      {:noreply, %{state | phase: :starting, recovered: local_names}}
    end
  end

  def handle_info({:start_next, []}, state) do
    Logger.info("Autostart: complete — recovered #{length(state.recovered)} VM(s)",
      recovered: state.recovered,
      failed: state.failed
    )

    {:noreply, %{state | phase: :complete}}
  end

  def handle_info({:start_next, [vm | rest]}, state) do
    Logger.info("Autostart: starting #{vm.name}", vm: vm.name, ip: vm[:ip])

    case start_vm(vm) do
      {:ok, _} ->
        Logger.info("Autostart: #{vm.name} started successfully")
        # Brief delay between starts for rolling behavior
        Process.send_after(self(), {:start_next, rest}, @vm_start_delay)
        {:noreply, %{state | recovered: [vm.name | state.recovered]}}

      {:error, reason} ->
        Logger.warning("Autostart: #{vm.name} failed to start: #{inspect(reason)}")
        Process.send_after(self(), {:start_next, rest}, @vm_start_delay)
        {:noreply, %{state | failed: [{vm.name, reason} | state.failed]}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Recovery strategies

  defp recover_local do
    {:ok, count} = Fusebox.VM.recover_instances()

    # Get names of VMs that are now running (just recovered)
    {:ok, vms} = Fusebox.VM.list()

    names = Enum.map(vms, fn vm -> vm.name end)

    {count, names}
  end

  # Phase 1.5 (B-097 #3): turn durable cold-start intents into VMs to (re)start.
  # An intent whose VM is already running (adopted or fresh-started above) is
  # skipped; one past the attempt cap is abandoned explicitly (logged + marker +
  # telemetry) rather than relaunched, so a never-bootable VM stops churning the
  # host. The opts are the original start opts (env_file, sidecar_drive, cluster
  # config, …) so the relaunch is faithful — unlike cluster/static recovery which
  # only carries image/memory/cpu/ip.
  @doc false
  def recover_interrupted_starts(already_running) do
    Fusebox.VM.StartIntent.list_pending()
    |> Enum.reject(fn intent -> intent.name in already_running end)
    |> Enum.flat_map(fn %{name: name, attempts: attempts, opts: opts} ->
      case Fusebox.VM.StartIntent.decide(attempts) do
        :relaunch ->
          Logger.info("Autostart: resuming interrupted cold start (attempt #{attempts + 1})",
            vm: name
          )

          [%{name: name, opts: opts, source: :intent}]

        {:abandon, reason} ->
          Fusebox.VM.StartIntent.abandon(name, reason)
          []
      end
    end)
  end

  # B-1705: cluster recovery restarts a VM from a peer's memory of it — image,
  # memory, cpu, ip only — which boots the same empty guest as a lossy phase-1
  # revival. Off unless `:lossy_boot_revival` is set; the VM's owner
  # (reconciler / OpsCenterWatchdog) recreates it faithfully instead.
  defp recover_from_cluster(already_running) do
    if Application.get_env(:fusebox, :lossy_boot_revival, false) do
      recover_from_cluster_peers(already_running)
    else
      Logger.info(
        "Autostart: cluster recovery skipped — VMs are recreated by their owners (B-1705)"
      )

      []
    end
  end

  defp recover_from_cluster_peers(already_running) do
    peers = Fusebox.ClusterConnector.peers()

    if peers == [] do
      Logger.debug("Autostart: no cluster peers configured, skipping cluster recovery")
      []
    else
      # Wait for at least one peer to connect
      case wait_for_peer(peers, @cluster_connect_timeout) do
        {:ok, connected_peer} ->
          Logger.info("Autostart: querying #{connected_peer} for VMs that were on this node")
          query_peer_for_our_vms(connected_peer, already_running)

        :timeout ->
          Logger.info("Autostart: no peers connected within timeout, skipping cluster recovery")
          []
      end
    end
  end

  defp wait_for_peer(peers, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    wait_for_peer_loop(peers, deadline)
  end

  defp wait_for_peer_loop(peers, deadline) do
    now = System.monotonic_time(:millisecond)

    if now >= deadline do
      :timeout
    else
      connected = Node.list()

      case Enum.find(peers, fn p -> p in connected end) do
        nil ->
          Process.sleep(@cluster_poll_interval)
          wait_for_peer_loop(peers, deadline)

        peer ->
          {:ok, peer}
      end
    end
  end

  defp query_peer_for_our_vms(peer, already_running) do
    case :rpc.call(peer, Fusebox.VMRegistry, :remembered_vms_for_node, [node()], 10_000) do
      {:badrpc, reason} ->
        Logger.warning("Autostart: RPC to #{peer} failed: #{inspect(reason)}")
        []

      vms when is_list(vms) ->
        vms
        |> Enum.reject(fn vm -> vm.name in already_running end)
        |> Enum.map(fn vm ->
          %{
            name: vm.name,
            ip: vm[:ip],
            image: vm[:image],
            memory: vm[:memory] || 512,
            cpu: vm[:cpu] || 1,
            cluster_bridge: vm[:cluster_bridge],
            cluster_ip: vm[:cluster_ip],
            persistent: vm[:persistent],
            source: :cluster
          }
        end)
    end
  end

  defp recover_from_config(already_running) do
    case System.get_env("FUSEBOX_AUTOSTART_VMS") do
      nil ->
        []

      "" ->
        []

      config_str ->
        # Format: "name:image:memory:cpu:ip,name:image:memory:cpu:ip"
        config_str
        |> String.split(",", trim: true)
        |> Enum.map(&parse_autostart_entry/1)
        |> Enum.reject(&is_nil/1)
        |> Enum.reject(fn vm -> vm.name in already_running end)
    end
  end

  defp parse_autostart_entry(entry) do
    case String.split(String.trim(entry), ":", parts: 5) do
      [name, image, memory, cpu, ip] ->
        %{
          name: name,
          image: image,
          memory: String.to_integer(memory),
          cpu: String.to_integer(cpu),
          ip: ip,
          source: :config
        }

      [name, image] ->
        %{
          name: name,
          image: image,
          memory: 512,
          cpu: 1,
          ip: nil,
          source: :config
        }

      _ ->
        Logger.warning("Autostart: invalid config entry: #{entry}")
        nil
    end
  end

  # VM startup

  # Phase 1.5 intents carry the full original start opts — relaunch verbatim so
  # env_file / sidecar_drive / cluster config survive (B-097 #3).
  defp start_vm(%{source: :intent, name: name, opts: opts}) do
    Fusebox.VM.start(name, opts)
  end

  defp start_vm(vm) do
    opts =
      [
        image: vm.image,
        memory: vm.memory,
        cpu: vm.cpu
      ]
      |> maybe_add(:ip, vm[:ip])
      |> maybe_add(:persistent, vm[:persistent])
      |> maybe_add(:cluster_bridge, vm[:cluster_bridge])
      |> maybe_add(:cluster_ip, vm[:cluster_ip])

    Fusebox.VM.start(vm.name, opts)
  end

  defp maybe_add(opts, _key, nil), do: opts
  defp maybe_add(opts, _key, ""), do: opts
  defp maybe_add(opts, key, value), do: Keyword.put(opts, key, value)
end
