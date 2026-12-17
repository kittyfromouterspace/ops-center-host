defmodule Fusebox.Deploy do
  @moduledoc """
  Orchestrates the full post-deploy sequence for a project.

  Handles: inject new release into image → invalidate stale snapshots →
  refresh pool → return. Single call from ops-center replaces the
  multi-step deploy dance.
  """

  require Logger

  @doc """
  Execute a full deploy sequence for a project.

  ## Steps

  1. Inject the release tarball into the base image to create a new deploy image
  2. Invalidate stale pool VMs (their rootfs is outdated)
  3. Drain the VM pool of stale VMs
  4. Replenish the pool with fresh VMs from the new image

  ## Options

    * `:base_image` - Path to base rootfs image (required)
    * `:tarball` - Path to release tarball (required)
    * `:output_image` - Path for the output deploy image (required)
    * `:env_file` - Path to env file to bake into image (optional)
    * `:packages_file` - Path to packages manifest to install via apk (optional)
    * `:fallback_base_image` - Fallback base image path (optional)
    * `:pool_types` - List of pool image types to refresh (default: [:base])
    * `:drain_timeout` - Timeout for draining pool in ms (default: 60_000)
    * `:skip_pool_refresh` - Skip pool drain+replenish (default: false)

  Returns `{:ok, %{image: path, pool_refreshed: boolean}}` on success.
  """
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(project, opts) do
    start_time = System.monotonic_time(:microsecond)

    Logger.info("Deploy starting", project: project, opts: inspect(Keyword.keys(opts)))

    Fusebox.LockManager.with_lock({:deploy, project}, 600_000, fn ->
      with {:ok, image_result} <- inject_image(opts),
           :ok <- maybe_refresh_pool(opts) do
        duration = System.monotonic_time(:microsecond) - start_time

        :telemetry.execute([:fusebox, :deploy, :run], %{duration: duration}, %{
          project: project,
          image: image_result.output_image
        })

        Logger.info("Deploy completed",
          project: project,
          image: image_result.output_image,
          duration_s: Float.round(duration / 1_000_000, 2)
        )

        {:ok,
         %{
           image: image_result.output_image,
           pool_refreshed: !Keyword.get(opts, :skip_pool_refresh, false)
         }}
      else
        {:error, reason} ->
          Logger.error("Deploy failed", project: project, reason: inspect(reason))
          {:error, reason}
      end
    end)
  end

  @doc """
  Execute deploy across all nodes in the cluster.

  Runs `run/2` on every Fusebox node in the cluster (sequentially to avoid
  resource contention). Each node injects its own copy of the image and
  refreshes its local pool.

  ## Options

  Same as `run/2` plus:
    * `:parallel` - Run on all nodes in parallel (default: false)

  """
  @spec run_cluster(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_cluster(project, opts) do
    parallel = Keyword.get(opts, :parallel, false)
    peers = Fusebox.ClusterConnector.connected_peers()
    all_nodes = [node() | peers]

    results =
      if parallel do
        all_nodes
        |> Task.async_stream(
          fn target ->
            if target == node() do
              {target, run(project, opts)}
            else
              {target, :rpc.call(target, __MODULE__, :run, [project, opts], 600_000)}
            end
          end,
          timeout: 600_000,
          ordered: false
        )
        |> Enum.map(fn {:ok, result} -> result end)
      else
        Enum.map(all_nodes, fn target ->
          if target == node() do
            {target, run(project, opts)}
          else
            result = :rpc.call(target, __MODULE__, :run, [project, opts], 600_000)
            {target, result}
          end
        end)
      end

    errors =
      results
      |> Enum.filter(fn {_node, result} ->
        match?({:error, _}, result) || match?({:badrpc, _}, result)
      end)

    if errors == [] do
      {:ok, %{nodes: Enum.map(results, fn {n, {:ok, r}} -> {n, r} end) |> Map.new()}}
    else
      {:error, {:partial_failure, errors}}
    end
  end

  # Private

  defp inject_image(opts) do
    packages_file = Keyword.get(opts, :packages_file)

    Fusebox.Image.inject(
      base_image: Keyword.fetch!(opts, :base_image),
      tarball: Keyword.fetch!(opts, :tarball),
      output_image: Keyword.fetch!(opts, :output_image),
      fallback_base_image: Keyword.get(opts, :fallback_base_image),
      env_file: Keyword.get(opts, :env_file),
      packages_file: packages_file,
      # B-055: forward the target rootfs size so Image.inject can grow the
      # ext4. Without this passthrough the option was silently dropped here
      # and disk_size_mb never resized anything.
      size_mb: Keyword.get(opts, :size_mb)
    )
  end

  defp maybe_refresh_pool(opts) do
    if Keyword.get(opts, :skip_pool_refresh, false) do
      :ok
    else
      refresh_pool(opts)
    end
  end

  defp refresh_pool(_opts) do
    if Fusebox.Config.pool_enabled?() do
      Logger.info("Refreshing VM pool after deploy")

      # Drain existing pool VMs (they have old image)
      drain_pool()

      # Trigger replenish — the Pool GenServer will boot new VMs from the updated image
      send(Fusebox.Pool, :fill_pool)

      :ok
    else
      :ok
    end
  end

  defp drain_pool do
    case Fusebox.Pool.local_status() do
      status when is_map(status) ->
        # For each pool type, claim and stop all ready VMs
        # The pool will auto-replenish from fill_pool message
        Enum.each(status, fn {type, %{ready: ready_count}} ->
          if ready_count > 0 do
            drain_type_vms(type, ready_count)
          end
        end)

      _ ->
        :ok
    end
  end

  defp drain_type_vms(_type, 0), do: :ok

  defp drain_type_vms(type, remaining) do
    case Fusebox.Pool.claim(type, 5_000) do
      {:ok, %{name: name}} ->
        Task.Supervisor.start_child(Fusebox.TaskSupervisor, fn ->
          Fusebox.VM.stop(name, force: true)
        end)

        drain_type_vms(type, remaining - 1)

      _ ->
        :ok
    end
  end
end
