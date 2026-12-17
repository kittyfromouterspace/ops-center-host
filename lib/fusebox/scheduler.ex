defmodule Fusebox.Scheduler do
  @moduledoc """
  Cluster-wide capacity tracking and VM placement.

  Each Fusebox node runs a Scheduler GenServer that tracks local capacity
  (memory, CPU, VM count) and coordinates cross-node VM placement within
  the cluster.

  Supports two placement modes:
  - deploy/2: Multi-VM deployment with anti-affinity (spread across servers)
  - place_one/2: Single VM placement on the best available node

  The Scheduler does not over-commit: if a placement would exceed capacity,
  it returns {:error, :insufficient_capacity}.
  """
  use GenServer

  require Logger

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Report this node's current capacity."
  @spec capacity() :: map()
  def capacity do
    GenServer.call(__MODULE__, :capacity)
  end

  @doc "Query capacity across all nodes in the cluster."
  @spec cluster_capacity() :: [%{node: atom(), capacity: map()}]
  def cluster_capacity do
    local = %{node: node(), capacity: capacity()}

    peers =
      Fusebox.ClusterConnector.connected_peers()
      |> Enum.map(fn peer ->
        case :rpc.call(peer, __MODULE__, :capacity, [], 5_000) do
          {:badrpc, _reason} -> nil
          cap -> %{node: peer, capacity: cap}
        end
      end)
      |> Enum.reject(&is_nil/1)

    [local | peers]
  end

  @doc """
  Deploy N VMs across the cluster with anti-affinity.

  Places VMs on different servers to maximize availability.
  Returns the list of instances with their assigned servers and IPs.
  """
  @spec deploy(String.t(), map()) :: {:ok, %{instances: [map()]}} | {:error, term()}
  def deploy(project, opts) do
    start_time = System.monotonic_time(:microsecond)
    count = Map.get(opts, :count, 1)
    anti_affinity = Map.get(opts, :anti_affinity, true)

    # Get cluster-wide capacity
    capacities = cluster_capacity()

    # Sort nodes by available capacity (most free first)
    sorted =
      capacities
      |> Enum.filter(fn %{capacity: cap} ->
        cap.vm_count < cap.max_vms &&
          cap.used_memory_mb + Map.get(opts, :memory, 512) <= cap.total_memory_mb &&
          cap.used_cpu + Map.get(opts, :cpu, 1) <= cap.total_cpu
      end)
      |> Enum.sort_by(
        fn %{capacity: cap} ->
          cap.total_memory_mb - cap.used_memory_mb
        end,
        :desc
      )

    if anti_affinity do
      deploy_with_anti_affinity(project, opts, sorted, count, start_time)
    else
      deploy_packed(project, opts, sorted, count, start_time)
    end
  end

  @doc """
  Place a single VM on the best available node in the cluster.

  Checks the pool first (if pool type specified), then falls back
  to capacity-based placement.
  """
  @spec place_one(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def place_one(name, opts) do
    start_time = System.monotonic_time(:microsecond)

    # Try pool first if pool type specified
    result =
      if pool_type = Map.get(opts, :pool) do
        try_pool_claim(pool_type, opts)
      else
        nil
      end

    result =
      case result do
        {:ok, _} = success ->
          success

        _ ->
          # Fall back to capacity-based placement
          place_on_best_node(name, opts)
      end

    duration = System.monotonic_time(:microsecond) - start_time

    case result do
      {:ok, instance} ->
        :telemetry.execute([:fusebox, :scheduler, :place_one], %{duration: duration}, %{
          name: name,
          server: instance[:server] || node()
        })

        {:ok, instance}

      {:error, reason} ->
        if reason == :insufficient_capacity do
          :telemetry.execute([:fusebox, :scheduler, :insufficient_capacity], %{}, %{
            requested_memory: Map.get(opts, :memory, 512),
            requested_cpu: Map.get(opts, :cpu, 1)
          })
        end

        {:error, reason}
    end
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    config = Fusebox.Config.scheduler_config()

    state = %{
      max_vms: Keyword.get(config, :max_vms, 50),
      total_memory_mb: Keyword.get(config, :total_memory_mb, 32_768),
      total_cpu: Keyword.get(config, :total_cpu, 16)
    }

    Logger.info("Scheduler started",
      max_vms: state.max_vms,
      total_memory_mb: state.total_memory_mb,
      total_cpu: state.total_cpu
    )

    {:ok, state}
  end

  @impl true
  def handle_call(:capacity, _from, state) do
    # Calculate current usage from VMRegistry
    local_vms = Fusebox.VMRegistry.list_on_node(node())

    used_memory =
      Enum.reduce(local_vms, 0, fn vm, acc ->
        acc + (vm[:memory] || 512)
      end)

    used_cpu =
      Enum.reduce(local_vms, 0, fn vm, acc ->
        acc + (vm[:cpu] || 1)
      end)

    capacity = %{
      total_memory_mb: state.total_memory_mb,
      used_memory_mb: used_memory,
      total_cpu: state.total_cpu,
      used_cpu: used_cpu,
      vm_count: length(local_vms),
      max_vms: state.max_vms
    }

    {:reply, capacity, state}
  end

  # Private helpers

  defp deploy_with_anti_affinity(project, opts, sorted_nodes, count, start_time) do
    if length(sorted_nodes) < count do
      {:error, :insufficient_capacity}
    else
      # Take one VM per node for anti-affinity
      selected = Enum.take(sorted_nodes, count)

      results =
        selected
        |> Enum.with_index()
        |> Enum.map(fn {%{node: target_node}, idx} ->
          vm_name = "#{project}-#{suffix(idx)}"

          vm_opts =
            opts
            |> Map.to_list()
            |> Keyword.put(:image, Map.get(opts, :image))

          if target_node == node() do
            case Fusebox.VM.start(vm_name, vm_opts) do
              {:ok, %{ip: ip}} ->
                {:ok, %{server: target_node, name: vm_name, ip: ip}}

              {:error, reason} ->
                {:error, reason}
            end
          else
            case :rpc.call(target_node, Fusebox.VM, :start, [vm_name, vm_opts], 300_000) do
              {:ok, %{ip: ip}} ->
                {:ok, %{server: target_node, name: vm_name, ip: ip}}

              {:error, reason} ->
                {:error, reason}

              {:badrpc, reason} ->
                {:error, {:rpc_failed, reason}}
            end
          end
        end)

      errors = Enum.filter(results, &match?({:error, _}, &1))

      if errors == [] do
        instances = Enum.map(results, fn {:ok, inst} -> inst end)
        duration = System.monotonic_time(:microsecond) - start_time

        :telemetry.execute([:fusebox, :scheduler, :deploy], %{duration: duration}, %{
          project: project,
          count: count,
          servers: Enum.map(instances, & &1.server)
        })

        {:ok, %{instances: instances}}
      else
        # Rollback successful starts on failure
        results
        |> Enum.filter(&match?({:ok, _}, &1))
        |> Enum.each(fn {:ok, %{server: server, name: name}} ->
          if server == node() do
            Fusebox.VM.stop(name, force: true)
          else
            :rpc.call(server, Fusebox.VM, :stop, [name, [force: true]], 30_000)
          end
        end)

        {:error, {:partial_failure, errors}}
      end
    end
  end

  defp deploy_packed(project, opts, sorted_nodes, count, start_time) do
    if sorted_nodes == [] do
      {:error, :insufficient_capacity}
    else
      # Pack VMs onto the node with most capacity
      %{node: target_node} = hd(sorted_nodes)

      results =
        Enum.map(0..(count - 1), fn idx ->
          vm_name = "#{project}-#{suffix(idx)}"

          vm_opts =
            opts
            |> Map.to_list()
            |> Keyword.put(:image, Map.get(opts, :image))

          if target_node == node() do
            Fusebox.VM.start(vm_name, vm_opts)
          else
            :rpc.call(target_node, Fusebox.VM, :start, [vm_name, vm_opts], 300_000)
          end
        end)

      instances =
        results
        |> Enum.filter(&match?({:ok, _}, &1))
        |> Enum.map(fn {:ok, %{ip: ip}} ->
          %{server: target_node, ip: ip}
        end)

      duration = System.monotonic_time(:microsecond) - start_time

      :telemetry.execute([:fusebox, :scheduler, :deploy], %{duration: duration}, %{
        project: project,
        count: count,
        servers: [target_node]
      })

      {:ok, %{instances: instances}}
    end
  end

  defp place_on_best_node(name, opts) do
    memory = Map.get(opts, :memory, 512)
    cpu = Map.get(opts, :cpu, 1)

    capacities = cluster_capacity()

    best =
      capacities
      |> Enum.filter(fn %{capacity: cap} ->
        cap.vm_count < cap.max_vms &&
          cap.used_memory_mb + memory <= cap.total_memory_mb &&
          cap.used_cpu + cpu <= cap.total_cpu
      end)
      |> Enum.sort_by(
        fn %{capacity: cap} ->
          cap.total_memory_mb - cap.used_memory_mb
        end,
        :desc
      )
      |> List.first()

    case best do
      nil ->
        {:error, :insufficient_capacity}

      %{node: target_node} ->
        vm_opts = Map.to_list(opts)

        if target_node == node() do
          case Fusebox.VM.start(name, vm_opts) do
            {:ok, %{ip: ip}} ->
              {:ok, %{server: target_node, name: name, ip: ip}}

            {:error, reason} ->
              {:error, reason}
          end
        else
          case :rpc.call(target_node, Fusebox.VM, :start, [name, vm_opts], 180_000) do
            {:ok, %{ip: ip}} ->
              {:ok, %{server: target_node, name: name, ip: ip}}

            {:error, reason} ->
              {:error, reason}

            {:badrpc, reason} ->
              {:error, {:rpc_failed, reason}}
          end
        end
    end
  end

  defp try_pool_claim(pool_type, _opts) do
    if Fusebox.Config.pool_enabled?() do
      try do
        Fusebox.Pool.claim(pool_type)
      rescue
        _ -> nil
      catch
        _, _ -> nil
      end
    else
      nil
    end
  end

  defp suffix(0), do: "a"
  defp suffix(1), do: "b"
  defp suffix(2), do: "c"
  defp suffix(3), do: "d"
  defp suffix(n), do: Integer.to_string(n)
end
