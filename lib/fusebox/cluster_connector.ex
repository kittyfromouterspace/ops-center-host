defmodule Fusebox.ClusterConnector do
  @moduledoc """
  Cluster membership API for Fusebox.

  Delegates node discovery and self-healing to libcluster (configured via
  `:libcluster, :topologies` in runtime.exs). This module preserves the
  `peers/0` and `connected_peers/0` API used by Scheduler, Deploy,
  Autostart, and Pool.

  The configured peer list is stored at init time from CLUSTER_NODES and
  made available via `peers/0`. `connected_peers/0` filters that list
  against `Node.list/0` for the currently reachable subset.
  """

  use GenServer

  require Logger

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Return the list of configured peer nodes."
  @spec peers() :: [atom()]
  def peers do
    GenServer.call(__MODULE__, :peers)
  end

  @doc "Return currently connected peer nodes."
  @spec connected_peers() :: [atom()]
  def connected_peers do
    GenServer.call(__MODULE__, :connected_peers)
  end

  @doc """
  B-1440: fusebox nodes that are CONNECTED but absent from `CLUSTER_NODES`.

  `connected_peers/0` is the INTERSECTION of the configured list with
  `Node.list/0`, so a peer missing from this host's config is indistinguishable
  from one that is down — it is simply never considered. Anything that iterates
  `connected_peers/0` to act on "the cluster" therefore skips it silently.

  That is not hypothetical. host7 joined in B-659 and `/etc/fusebox/env` was
  never re-rendered on the hosts that already existed, so host4/5/6 had no idea
  it was a peer. Every `distribute-prebaked` skipped it for seven weeks while
  reporting success, and host7 kept assembling VMs from a stale base image. The
  cluster was asymmetric: host7 saw everyone, nobody saw host7.

  A non-empty result means this node's `CLUSTER_NODES` is stale — re-render
  `/etc/fusebox/env` and restart fusebox here, since `parse_cluster_nodes/0` runs
  once at `init/1` and never refreshes.
  """
  @spec unconfigured_peers() :: [atom()]
  def unconfigured_peers do
    GenServer.call(__MODULE__, :unconfigured_peers)
  end

  @doc """
  Pure core of `unconfigured_peers/0`: visible fusebox nodes minus configured.

  Split out so the membership arithmetic is testable without a running cluster.
  Non-fusebox nodes (ops_center guests, `rpc-*` CLI callers, remsh shells) are
  filtered out — they are never distribution targets and would be noise.
  """
  @spec unconfigured(configured :: [atom()], visible :: [atom()]) :: [atom()]
  def unconfigured(configured, visible) do
    visible
    |> Enum.filter(&String.starts_with?(Atom.to_string(&1), "fusebox@"))
    |> Kernel.--(configured)
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    peer_nodes = parse_cluster_nodes()
    Logger.info("ClusterConnector: configured peers #{inspect(peer_nodes)}")
    {:ok, %{peers: peer_nodes}}
  end

  @impl true
  def handle_call(:peers, _from, state) do
    {:reply, state.peers, state}
  end

  def handle_call(:connected_peers, _from, state) do
    connected = Enum.filter(state.peers, &(&1 in Node.list()))
    {:reply, connected, state}
  end

  def handle_call(:unconfigured_peers, _from, state) do
    {:reply, unconfigured(state.peers, Node.list()), state}
  end

  defp parse_cluster_nodes do
    case System.get_env("CLUSTER_NODES") do
      nil ->
        []

      "" ->
        []

      nodes_str ->
        nodes_str
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.map(&String.to_atom/1)
        |> Enum.reject(&(&1 == node()))
    end
  end
end
