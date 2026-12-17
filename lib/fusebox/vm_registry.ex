defmodule Fusebox.VMRegistry do
  @moduledoc """
  Cluster-wide VM state registry using Phoenix PubSub for replication.

  Each VM is tracked locally and broadcast to all peers via PubSub.
  The registry merges state from all nodes to provide a cluster-wide
  view of running VMs.

  This replaces Phoenix.Presence (which requires the full phoenix dep)
  with a lighter approach: each node maintains a local ETS table of its
  VMs, and broadcasts changes over PubSub. Peers receive updates and
  maintain a full cluster map.

  Topic: "vms"
  Key: vm_name
  Meta: %{node: node(), ip: ip, status: :running, memory: 512, cpu: 1, image: path}
  """
  use GenServer

  require Logger

  @topic "vms"
  @sync_interval 30_000

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Track a VM in the cluster registry."
  @spec track(pid(), String.t(), map()) :: {:ok, :tracked} | {:error, term()}
  def track(_pid, vm_name, meta) when is_map(meta) do
    GenServer.call(__MODULE__, {:track, vm_name, Map.put(meta, :node, node())})
  end

  @doc "Update a VM's metadata in the registry."
  @spec update(pid(), String.t(), map()) :: {:ok, :updated} | {:error, term()}
  def update(_pid, vm_name, meta) when is_map(meta) do
    GenServer.call(__MODULE__, {:update, vm_name, Map.put(meta, :node, node())})
  end

  @doc "Untrack a VM from the registry."
  @spec untrack(pid(), String.t()) :: :ok
  def untrack(_pid, vm_name) do
    GenServer.cast(__MODULE__, {:untrack, vm_name})
  end

  @doc "List all VMs across the cluster."
  @spec list_all() :: map()
  def list_all do
    GenServer.call(__MODULE__, :list_all)
  end

  @doc "Get a specific VM's info."
  @spec get(String.t()) :: map() | nil
  def get(vm_name) do
    GenServer.call(__MODULE__, {:get, vm_name})
  end

  @doc "List all VMs on a specific node."
  @spec list_on_node(atom()) :: [map()]
  def list_on_node(target_node) do
    GenServer.call(__MODULE__, {:list_on_node, target_node})
  end

  @doc """
  List VMs that were last seen on a specific node (from remote state only).

  Used by Autostart to query a peer for what VMs were running on a
  recently-restarted node. Returns the peer's last-known state.
  """
  @spec remembered_vms_for_node(atom()) :: [map()]
  def remembered_vms_for_node(target_node) do
    GenServer.call(__MODULE__, {:remembered_vms_for_node, target_node})
  end

  @doc "Count VMs across the cluster, grouped by node."
  @spec cluster_vm_counts() :: %{atom() => non_neg_integer()}
  def cluster_vm_counts do
    list_all()
    |> Enum.reduce(%{}, fn {_name, meta}, acc ->
      node = meta[:node]
      Map.update(acc, node, 1, &(&1 + 1))
    end)
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    Phoenix.PubSub.subscribe(Fusebox.PubSub, @topic)
    schedule_sync()
    {:ok, %{local: %{}, remote: %{}}}
  end

  @impl true
  def handle_call({:track, vm_name, meta}, _from, state) do
    new_local = Map.put(state.local, vm_name, meta)
    broadcast({:vm_tracked, node(), vm_name, meta})
    {:reply, {:ok, :tracked}, %{state | local: new_local}}
  end

  def handle_call({:update, vm_name, meta}, _from, state) do
    new_local = Map.put(state.local, vm_name, meta)
    broadcast({:vm_updated, node(), vm_name, meta})
    {:reply, {:ok, :updated}, %{state | local: new_local}}
  end

  def handle_call(:list_all, _from, state) do
    all = Map.merge(state.remote, state.local)
    {:reply, all, state}
  end

  def handle_call({:get, vm_name}, _from, state) do
    result =
      case Map.get(state.local, vm_name) do
        nil -> Map.get(state.remote, vm_name)
        meta -> meta
      end

    {:reply, result, state}
  end

  def handle_call({:list_on_node, target_node}, _from, state) do
    all = Map.merge(state.remote, state.local)

    vms =
      all
      |> Enum.filter(fn {_name, meta} -> meta[:node] == target_node end)
      |> Enum.map(fn {name, meta} -> Map.put(meta, :name, name) end)

    {:reply, vms, state}
  end

  def handle_call({:remembered_vms_for_node, target_node}, _from, state) do
    # Only check remote state — these are VMs we last heard about from peers
    vms =
      state.remote
      |> Enum.filter(fn {_name, meta} -> meta[:node] == target_node end)
      |> Enum.map(fn {name, meta} -> Map.put(meta, :name, name) end)

    {:reply, vms, state}
  end

  @impl true
  def handle_cast({:untrack, vm_name}, state) do
    new_local = Map.delete(state.local, vm_name)
    broadcast({:vm_untracked, node(), vm_name})
    {:noreply, %{state | local: new_local}}
  end

  @impl true
  def handle_info({:vm_tracked, from_node, vm_name, meta}, state) when from_node != node() do
    new_remote = Map.put(state.remote, vm_name, meta)
    {:noreply, %{state | remote: new_remote}}
  end

  def handle_info({:vm_updated, from_node, vm_name, meta}, state) when from_node != node() do
    new_remote = Map.put(state.remote, vm_name, meta)
    {:noreply, %{state | remote: new_remote}}
  end

  def handle_info({:vm_untracked, from_node, vm_name}, state) when from_node != node() do
    new_remote = Map.delete(state.remote, vm_name)
    {:noreply, %{state | remote: new_remote}}
  end

  def handle_info({:vm_sync, from_node, vms}, state) when from_node != node() do
    # Remove stale entries from this node, add fresh ones
    new_remote =
      state.remote
      |> Enum.reject(fn {_name, meta} -> meta[:node] == from_node end)
      |> Map.new()
      |> Map.merge(vms)

    {:noreply, %{state | remote: new_remote}}
  end

  def handle_info(:sync, state) do
    # Broadcast full local state to peers for consistency
    broadcast({:vm_sync, node(), state.local})
    schedule_sync()
    {:noreply, state}
  end

  # Ignore messages from self
  def handle_info({:vm_tracked, _, _, _}, state), do: {:noreply, state}
  def handle_info({:vm_updated, _, _, _}, state), do: {:noreply, state}
  def handle_info({:vm_untracked, _, _}, state), do: {:noreply, state}
  def handle_info({:vm_sync, _, _}, state), do: {:noreply, state}
  def handle_info(_msg, state), do: {:noreply, state}

  # Private helpers

  defp broadcast(message) do
    Phoenix.PubSub.broadcast(Fusebox.PubSub, @topic, message)
  end

  defp schedule_sync do
    Process.send_after(self(), :sync, @sync_interval)
  end
end
