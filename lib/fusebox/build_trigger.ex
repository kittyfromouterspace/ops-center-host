defmodule Fusebox.BuildTrigger do
  @moduledoc """
  Routes build requests from OpsCenter to the build agent VM.

  Called via `:rpc.call` from OpsCenter. If this node is not the build server,
  forwards the request to the configured build-server node
  (`config :fusebox, :build_server_node`, env `FUSEBOX_BUILD_SERVER_NODE`).

  ## Flow

      OpsCenter → RPC → any Fusebox → (forward if needed) → build_server Fusebox
        → RPC → build agent node (`config :fusebox, :build_agent_node`)
  """

  require Logger

  @rpc_timeout 15_000

  @doc """
  Trigger a build on the appropriate build agent.

  Routes to the glibc build agent for bare_metal deploys,
  musl build agent for everything else.

  Returns `{:ok, build_id}` or `{:error, reason}`.
  """
  @spec trigger(map()) :: {:ok, String.t()} | {:error, term()}
  def trigger(build_params) do
    if Fusebox.Config.role() == :build_server do
      do_trigger(build_params)
    else
      forward_to_build_server(build_params)
    end
  end

  defp forward_to_build_server(build_params) do
    case Application.get_env(:fusebox, :build_server_node) do
      node when is_atom(node) and not is_nil(node) -> forward_to_build_server(node, build_params)
      _ -> {:error, :build_server_not_configured}
    end
  end

  defp forward_to_build_server(build_server_node, build_params) do
    Logger.info(
      "BuildTrigger: forwarding to build server #{build_server_node} " <>
        "(project=#{build_params[:project_slug]})"
    )

    case :rpc.call(build_server_node, __MODULE__, :trigger, [build_params], @rpc_timeout) do
      {:badrpc, reason} ->
        Logger.error("BuildTrigger: RPC to build server failed: #{inspect(reason)}")

        {:error, {:rpc_to_build_server_failed, reason}}

      result ->
        result
    end
  end

  defp do_trigger(build_params) do
    case select_build_agent(build_params[:deploy_mode]) do
      nil -> {:error, :build_agent_not_configured}
      agent_node -> do_trigger(agent_node, build_params)
    end
  end

  defp do_trigger(agent_node, build_params) do
    Logger.info(
      "BuildTrigger: dispatching to #{agent_node} " <>
        "(project=#{build_params[:project_slug]}, deploy_mode=#{build_params[:deploy_mode]})"
    )

    ensure_connected(agent_node)

    with {:ok, build} <- rpc_create_build(agent_node, build_params),
         :ok <- rpc_start_pipeline(agent_node, build.id) do
      Logger.info("BuildTrigger: build started (build_id=#{build.id}, agent=#{agent_node})")
      {:ok, build.id}
    end
  end

  defp select_build_agent(_), do: Fusebox.Config.build_agent_node()

  defp ensure_connected(node) do
    unless node in Node.list() do
      Logger.info("BuildTrigger: connecting to #{node}...")
      Node.connect(node)
      Process.sleep(100)
    end
  end

  defp rpc_create_build(agent_node, params) do
    case :rpc.call(agent_node, BuildAgent.BuildTracker, :create_build, [params], @rpc_timeout) do
      {:ok, build} ->
        {:ok, build}

      {:badrpc, reason} ->
        {:error, {:build_agent_unreachable, agent_node, reason}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rpc_start_pipeline(agent_node, build_id) do
    case :rpc.call(
           agent_node,
           Task.Supervisor,
           :start_child,
           [BuildAgent.TaskSupervisor, BuildAgent.BuildPipeline, :run, [build_id]],
           @rpc_timeout
         ) do
      {:ok, _pid} -> :ok
      {:badrpc, reason} -> {:error, {:pipeline_start_failed, agent_node, reason}}
      {:error, reason} -> {:error, reason}
    end
  end
end
