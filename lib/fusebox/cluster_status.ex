defmodule Fusebox.ClusterStatus do
  @moduledoc """
  Provides a cluster-wide status snapshot from the infrastructure layer's
  perspective. Called via RPC from OpsCenter to populate the "looking glass"
  cluster mesh view.

  Returns the reporting node's view of all peers, their versions, VM counts,
  and connectivity — without creating any new connections.
  """

  @rpc_timeout 3_000

  @doc """
  Returns a snapshot of the cluster as seen by this Fusebox node.

  The result is a map with:
    - `reporter` — the node that generated this snapshot
    - `reporter_version` — Fusebox version on the reporting node
    - `timestamp` — when the snapshot was taken
    - `nodes` — list of node status maps (self + peers + build agents)
  """
  def snapshot do
    self_node = node()
    peers = Fusebox.ClusterConnector.connected_peers()
    all_peers = Fusebox.ClusterConnector.peers()
    vm_counts = Fusebox.VMRegistry.cluster_vm_counts()

    fusebox_nodes =
      for peer <- Enum.uniq([self_node | all_peers]) do
        is_self = peer == self_node
        connected = is_self or peer in peers

        {version, vm_count} =
          if is_self do
            {Fusebox.version(), Map.get(vm_counts, self_node, 0)}
          else
            if connected do
              ver = safe_rpc(peer, Fusebox, :version, [])
              count = Map.get(vm_counts, peer, 0)
              {ver, count}
            else
              {nil, 0}
            end
          end

        %{
          node: peer,
          role: :fusebox,
          status: if(connected, do: :connected, else: :disconnected),
          version: version,
          vm_count: vm_count,
          self: is_self
        }
      end

    # Check build agent reachability cluster-wide.
    # The build agent runs on host1's bridge network, so only the build_server
    # Fusebox can reach it directly. Ask all connected peers if they can see it.
    build_agents =
      for ba <- configured_build_agents() do
        {connected, source_node} = cluster_aware_connected?(ba, self_node, peers)

        version =
          if connected do
            safe_rpc_via(ba, source_node, Application, :spec, [:build_agent, :vsn])
            |> then(fn
              nil -> nil
              v -> to_string(v)
            end)
          end

        %{
          node: ba,
          role: :build_agent,
          status: if(connected, do: :connected, else: :disconnected),
          version: version,
          vm_count: 0,
          self: false
        }
      end

    %{
      reporter: self_node,
      reporter_version: Fusebox.version(),
      timestamp: DateTime.utc_now(),
      nodes: fusebox_nodes ++ build_agents
    }
  end

  # Check if a node is reachable from this node or any connected peer.
  # Returns {true, source_node} where source_node can reach it, or {false, nil}.
  defp cluster_aware_connected?(target, self_node, connected_peers) do
    if target in Node.list() do
      {true, self_node}
    else
      Enum.find_value(connected_peers, {false, nil}, fn peer ->
        case safe_rpc(peer, :erlang, :nodes, []) do
          nodes when is_list(nodes) ->
            if target in nodes, do: {true, peer}

          _ ->
            nil
        end
      end)
    end
  end

  defp configured_build_agents do
    case Application.get_env(:fusebox, :build_agent_node) do
      nil -> []
      node -> [node]
    end
  end

  # RPC to target directly, or relay via a source node that can reach it
  defp safe_rpc_via(target, source, mod, fun, args) when source == node() do
    safe_rpc(target, mod, fun, args)
  end

  defp safe_rpc_via(target, source, mod, fun, args) do
    safe_rpc(source, :rpc, :call, [target, mod, fun, args, @rpc_timeout])
  end

  defp safe_rpc(node, mod, fun, args) do
    case :rpc.call(node, mod, fun, args, @rpc_timeout) do
      {:badrpc, _} -> nil
      result -> result
    end
  end
end
