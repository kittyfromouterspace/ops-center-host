defmodule Fusebox.VM.Supervisor do
  @moduledoc """
  DynamicSupervisor for Fusebox.VM.Instance GenServers.

  Each running Firecracker VM gets a supervised Instance process.
  """
  use DynamicSupervisor

  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc "Start a new VM instance under this supervisor."
  @spec start_instance(String.t(), keyword()) :: DynamicSupervisor.on_start_child()
  def start_instance(name, opts) do
    child_spec = {Fusebox.VM.Instance, [{:name, name} | opts]}
    DynamicSupervisor.start_child(__MODULE__, child_spec)
  end

  @doc "Adopt a running VM (reconnect to an existing systemd scope)."
  @spec adopt_instance(String.t(), keyword()) :: DynamicSupervisor.on_start_child()
  def adopt_instance(name, opts) do
    child_spec = {Fusebox.VM.Instance, [{:name, name}, {:adopt, true} | opts]}
    DynamicSupervisor.start_child(__MODULE__, child_spec)
  end

  @doc "Stop a VM instance."
  @spec stop_instance(pid()) :: :ok | {:error, :not_found}
  def stop_instance(pid) when is_pid(pid) do
    DynamicSupervisor.terminate_child(__MODULE__, pid)
  end

  @doc "List all running VM instance PIDs."
  @spec list_instances() :: [pid()]
  def list_instances do
    DynamicSupervisor.which_children(__MODULE__)
    |> Enum.filter(fn {_, pid, _, _} -> is_pid(pid) end)
    |> Enum.map(fn {_, pid, _, _} -> pid end)
  end
end
