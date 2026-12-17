defmodule Fusebox.Pool do
  @moduledoc """
  Cluster-wide pre-booted VM pool for fast session startup.

  Each node maintains its own local pool of warm VMs. The pool is
  queryable cluster-wide -- a claim request on any node can claim
  a VM from any peer's pool.

  Pool VMs are pre-booted and kept in a ready state. When claimed,
  a replacement is asynchronously booted. Stale VMs (older than max_age)
  are cleaned up periodically.

  Only started when pool sizes are configured.
  """
  use GenServer

  require Logger

  @stale_check_interval :timer.minutes(5)

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Claim a ready VM from the cluster pool.

  Checks local pool first, then queries peers.
  Returns the VM's name, IP, and owning server.
  """
  @spec claim(atom(), pos_integer()) ::
          {:ok, %{name: String.t(), ip: String.t(), server: atom()}} | {:error, :empty}
  def claim(image_type, timeout \\ 15_000) do
    start_time = System.monotonic_time(:microsecond)

    result =
      case GenServer.call(__MODULE__, {:claim_local, image_type}, timeout) do
        {:ok, _} = success ->
          success

        {:error, :empty} ->
          # Try peers
          claim_from_peers(image_type, timeout)
      end

    duration = System.monotonic_time(:microsecond) - start_time

    source =
      case result do
        {:ok, %{server: server}} when server == node() -> :local
        {:ok, _} -> :remote
        _ -> :none
      end

    if match?({:ok, _}, result) do
      :telemetry.execute([:fusebox, :pool, :claim], %{duration: duration}, %{
        image_type: image_type,
        source: source
      })
    end

    result
  end

  @doc """
  Claim a pool VM and configure it with a new name and environment variables.

  Combines claim + rename + env injection into a single operation.
  If any step fails after the claim, the error is returned but the VM
  is NOT automatically returned to the pool (it has been renamed/modified).

  ## Options

    * `:rename_to` - New name for the VM (required)
    * `:env` - Map of environment variables to inject (default: %{})
    * `:env_opts` - Options passed to `Fusebox.Env.push_to_vm/3` (e.g. `:remote_path`, `:post_push`)
    * `:health_port` - Port for post-configure health check (optional)
    * `:health_path` - Path for post-configure health check (default: "/health")
    * `:health_timeout` - Timeout for health check in ms (default: 60_000)

  """
  @spec claim_and_configure(atom(), pos_integer(), keyword()) ::
          {:ok, %{name: String.t(), ip: String.t(), server: atom()}} | {:error, term()}
  def claim_and_configure(image_type, timeout \\ 15_000, opts \\ []) do
    rename_to = Keyword.fetch!(opts, :rename_to)
    env = Keyword.get(opts, :env, %{})
    env_opts = Keyword.get(opts, :env_opts, [])

    with {:ok, claimed} <- claim(image_type, timeout),
         :ok <- do_rename(claimed, rename_to),
         :ok <- do_env_inject(claimed, rename_to, env, env_opts),
         :ok <- maybe_health_check(rename_to, claimed.ip, opts) do
      {:ok, %{claimed | name: rename_to}}
    else
      {:error, reason} ->
        Logger.warning("Pool claim_and_configure failed, cleaning up",
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  @doc "Return a VM to the pool."
  @spec release(String.t()) :: :ok
  def release(name) do
    GenServer.cast(__MODULE__, {:release, name})
  end

  @doc "Current pool status across the cluster."
  @spec cluster_status() :: map()
  def cluster_status do
    local = %{node() => local_status()}

    peers =
      Fusebox.ClusterConnector.connected_peers()
      |> Enum.map(fn peer ->
        case :rpc.call(peer, __MODULE__, :local_status, [], 5_000) do
          {:badrpc, _} -> nil
          status -> {peer, status}
        end
      end)
      |> Enum.reject(&is_nil/1)
      |> Map.new()

    Map.merge(local, peers)
  end

  @doc "Local pool status only."
  @spec local_status() :: map()
  def local_status do
    GenServer.call(__MODULE__, :local_status)
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    config = Fusebox.Config.pool_config()
    sizes = Keyword.get(config, :sizes, %{})
    max_age = Keyword.get(config, :max_age, :timer.hours(1))
    snapshot_restore = Keyword.get(config, :snapshot_restore, false)

    state = %{
      sizes: sizes,
      max_age: max_age,
      snapshot_restore: snapshot_restore,
      # %{image_type => [%{name: ..., ip: ..., booted_at: ...}]}
      ready: Map.new(Map.keys(sizes), fn type -> {type, []} end),
      booting: Map.new(Map.keys(sizes), fn type -> {type, 0} end)
    }

    # Schedule initial pool fill
    if map_size(sizes) > 0 do
      Process.send_after(self(), :fill_pool, 5_000)
      schedule_stale_check()
    end

    Logger.info("Pool started", sizes: inspect(sizes), max_age_h: div(max_age, 3_600_000))
    {:ok, state}
  end

  @impl true
  def handle_call({:claim_local, image_type}, _from, state) do
    ready_vms = Map.get(state.ready, image_type, [])

    case ready_vms do
      [] ->
        {:reply, {:error, :empty}, state}

      [vm | rest] ->
        new_ready = Map.put(state.ready, image_type, rest)
        new_state = %{state | ready: new_ready}

        # Async replenish
        send(self(), {:replenish, image_type})

        {:reply, {:ok, %{name: vm.name, ip: vm.ip, server: node()}}, new_state}
    end
  end

  def handle_call(:local_status, _from, state) do
    status =
      state.sizes
      |> Map.keys()
      |> Map.new(fn type ->
        ready_count = length(Map.get(state.ready, type, []))
        booting_count = Map.get(state.booting, type, 0)
        {type, %{ready: ready_count, booting: booting_count}}
      end)

    {:reply, status, state}
  end

  @impl true
  def handle_cast({:release, name}, state) do
    # Find which pool this VM belongs to and return it
    new_ready =
      Enum.reduce(state.sizes, state.ready, fn {type, _target}, acc ->
        entry = %{name: name, ip: nil, booted_at: System.monotonic_time(:millisecond)}

        case Fusebox.VM.ip(name) do
          {:ok, ip} ->
            Map.update(acc, type, [%{entry | ip: ip}], fn vms ->
              [%{entry | ip: ip} | vms]
            end)

          _ ->
            acc
        end
      end)

    {:noreply, %{state | ready: new_ready}}
  end

  @impl true
  def handle_info(:fill_pool, state) do
    new_state =
      Enum.reduce(state.sizes, state, fn {type, target_count}, acc ->
        current = length(Map.get(acc.ready, type, []))
        booting = Map.get(acc.booting, type, 0)
        needed = max(0, target_count - current - booting)

        if needed > 0 do
          Logger.info("Filling pool", type: type, needed: needed)
          boot_pool_vms(type, needed)
          put_in(acc.booting[type], (acc.booting[type] || 0) + needed)
        else
          acc
        end
      end)

    {:noreply, new_state}
  end

  def handle_info({:replenish, image_type}, state) do
    start_time = System.monotonic_time(:microsecond)
    target = Map.get(state.sizes, image_type, 0)
    current = length(Map.get(state.ready, image_type, []))
    booting = Map.get(state.booting, image_type, 0)
    needed = max(0, target - current - booting)

    new_state =
      if needed > 0 do
        boot_pool_vms(image_type, needed)
        duration = System.monotonic_time(:microsecond) - start_time

        :telemetry.execute([:fusebox, :pool, :replenish], %{duration: duration}, %{
          image_type: image_type
        })

        put_in(state.booting[image_type], booting + needed)
      else
        state
      end

    {:noreply, new_state}
  end

  def handle_info({:pool_vm_ready, image_type, name, ip}, state) do
    entry = %{name: name, ip: ip, booted_at: System.monotonic_time(:millisecond)}
    new_ready = Map.update(state.ready, image_type, [entry], fn vms -> vms ++ [entry] end)
    new_booting = Map.update(state.booting, image_type, 0, fn count -> max(0, count - 1) end)

    Logger.debug("Pool VM ready", type: image_type, name: name, ip: ip)
    {:noreply, %{state | ready: new_ready, booting: new_booting}}
  end

  def handle_info({:pool_vm_failed, image_type, _reason}, state) do
    new_booting = Map.update(state.booting, image_type, 0, fn count -> max(0, count - 1) end)
    {:noreply, %{state | booting: new_booting}}
  end

  def handle_info(:stale_check, state) do
    now = System.monotonic_time(:millisecond)
    max_age = state.max_age

    {new_ready, stale_count} =
      Enum.reduce(state.ready, {%{}, 0}, fn {type, vms}, {acc, count} ->
        {fresh, stale} =
          Enum.split_with(vms, fn vm ->
            now - vm.booted_at < max_age
          end)

        # Stop stale VMs
        Enum.each(stale, fn vm ->
          Task.Supervisor.start_child(Fusebox.TaskSupervisor, fn ->
            Fusebox.VM.stop(vm.name, force: true)
          end)
        end)

        {Map.put(acc, type, fresh), count + length(stale)}
      end)

    if stale_count > 0 do
      :telemetry.execute([:fusebox, :pool, :stale_cleanup], %{}, %{count: stale_count})
      Logger.info("Pool stale cleanup", removed: stale_count)
    end

    schedule_stale_check()
    {:noreply, %{state | ready: new_ready}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Private helpers

  defp do_rename(%{name: old_name, server: server}, new_name) do
    if server == node() do
      rename_local(old_name, new_name)
    else
      case :rpc.call(server, __MODULE__, :rename_local, [old_name, new_name], 10_000) do
        :ok -> :ok
        {:badrpc, reason} -> {:error, {:rename_failed, reason}}
        {:error, _} = err -> err
      end
    end
  end

  @doc false
  def rename_local(old_name, new_name) do
    case Fusebox.VMRegistry.get(old_name) do
      nil ->
        {:error, :vm_not_found}

      meta ->
        # Rename the Instance GenServer in the process registry so that
        # SSH.exec, VM.ip, Health.vm_health etc. can find it by the new name.
        case Fusebox.VM.Instance.rename(old_name, new_name) do
          :ok ->
            Fusebox.VMRegistry.untrack(self(), old_name)
            Fusebox.VMRegistry.track(self(), new_name, meta)
            :ok

          {:error, reason} ->
            {:error, {:rename_failed, reason}}
        end
    end
  end

  defp do_env_inject(_claimed, _name, env, _env_opts) when map_size(env) == 0, do: :ok

  defp do_env_inject(%{server: server}, name, env, env_opts) do
    content =
      Enum.map_join(env, "\n", fn {key, value} -> "#{key}=#{value}" end)

    slug = "vm-#{name}"

    if server == node() do
      env_inject_local(name, slug, content, env_opts)
    else
      case :rpc.call(
             server,
             __MODULE__,
             :env_inject_local,
             [name, slug, content, env_opts],
             30_000
           ) do
        :ok -> :ok
        {:badrpc, reason} -> {:error, {:env_inject_failed, reason}}
        {:error, _} = err -> err
      end
    end
  end

  @doc false
  def env_inject_local(vm_name, slug, content, env_opts \\ []) do
    with {:ok, %{path: env_path}} <- Fusebox.Env.write(slug, content),
         :ok <- Fusebox.Env.push_to_vm(vm_name, env_path, env_opts) do
      :ok
    end
  end

  defp maybe_health_check(_name, _ip, opts) do
    health_port = Keyword.get(opts, :health_port)

    if health_port do
      health_path = Keyword.get(opts, :health_path, "/health")
      health_timeout = Keyword.get(opts, :health_timeout, 60_000)
      # Use the renamed name for the health check
      rename_to = Keyword.fetch!(opts, :rename_to)

      poll_health(rename_to, health_port, health_path, health_timeout)
    else
      :ok
    end
  end

  defp poll_health(vm_name, port, path, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    do_poll_health(vm_name, port, path, deadline)
  end

  defp do_poll_health(vm_name, port, path, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :health_check_timeout}
    else
      case Fusebox.Health.vm_health(vm_name,
             port: port,
             path: path,
             timeout: min(5_000, remaining)
           ) do
        {:ok, %{healthy: true}} ->
          :ok

        _ ->
          Process.sleep(1_000)
          do_poll_health(vm_name, port, path, deadline)
      end
    end
  end

  defp claim_from_peers(image_type, timeout) do
    peers = Fusebox.ClusterConnector.connected_peers()

    Enum.find_value(peers, {:error, :empty}, fn peer ->
      case :rpc.call(peer, __MODULE__, :claim, [image_type, timeout], timeout) do
        {:ok, _} = result -> result
        _ -> nil
      end
    end)
  end

  defp boot_pool_vms(image_type, count) do
    parent = self()

    for _i <- 1..count do
      Task.Supervisor.start_child(Fusebox.TaskSupervisor, fn ->
        name = "pool-#{image_type}-#{:erlang.unique_integer([:positive])}"
        image = pool_image_path(image_type)

        case Fusebox.VM.start(name, image: image, memory: 512, cpu: 1) do
          {:ok, %{ip: ip}} ->
            send(parent, {:pool_vm_ready, image_type, name, ip})

          {:error, reason} ->
            Logger.warning("Pool VM boot failed", type: image_type, reason: inspect(reason))
            send(parent, {:pool_vm_failed, image_type, reason})
        end
      end)
    end
  end

  defp pool_image_path(image_type) do
    Path.join(Fusebox.Config.image_dir(), "#{image_type}-prebaked.ext4")
  end

  defp schedule_stale_check do
    Process.send_after(self(), :stale_check, @stale_check_interval)
  end
end
