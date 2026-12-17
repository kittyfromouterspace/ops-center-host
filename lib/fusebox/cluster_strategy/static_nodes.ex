defmodule Fusebox.ClusterStrategy.StaticNodes do
  @moduledoc """
  libcluster strategy that polls a static list of nodes for reconnection.

  Unlike `Cluster.Strategy.Epmd` (which connects once and exits), this
  strategy runs as a GenServer and periodically re-evaluates cluster
  membership, reconnecting dropped nodes automatically.

  ## Configuration

      config :libcluster,
        topologies: [
          peers: [
            strategy: Fusebox.ClusterStrategy.StaticNodes,
            config: [
              nodes: [:"fusebox@10.0.1.1", :"fusebox@10.0.2.1"],
              polling_interval: 15_000
            ]
          ]
        ]
  """

  use GenServer

  alias Cluster.Strategy.State

  @default_polling_interval 15_000

  def start_link([%State{} = state]) do
    GenServer.start_link(__MODULE__, [state])
  end

  @impl true
  def init([%State{config: config} = state]) do
    nodes = Keyword.get(config, :nodes, [])
    interval = Keyword.get(config, :polling_interval, @default_polling_interval)

    {:ok, %{state: state, nodes: nodes, interval: interval}, 0}
  end

  @impl true
  def handle_info(:timeout, state), do: handle_info(:poll, state)

  def handle_info(:poll, %{state: cluster_state, nodes: nodes, interval: interval} = state) do
    Cluster.Strategy.connect_nodes(
      cluster_state.topology,
      cluster_state.connect,
      cluster_state.list_nodes,
      nodes
    )

    Process.send_after(self(), :poll, interval)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}
end
