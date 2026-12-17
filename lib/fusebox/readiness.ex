defmodule Fusebox.ReadinessServer do
  @moduledoc """
  GenServer managing readiness signals for VM boot.

  Handles both FIFO-based readiness signals (for direct FIFO monitoring)
  and HTTP-based signals (from VM init scripts via HttpRouter).

  When a VM signals ready, this server notifies the corresponding
  VM.Instance GenServer to transition state.
  """
  use GenServer

  require Logger

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Signal that a VM's init has completed (basic readiness)."
  @spec signal_ready(String.t()) :: :ok
  def signal_ready(name) do
    GenServer.cast(__MODULE__, {:ready, name})
  end

  @doc "Signal that a VM's application is ready."
  @spec signal_app_ready(String.t()) :: :ok
  def signal_app_ready(name) do
    GenServer.cast(__MODULE__, {:app_ready, name})
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:ready, name}, state) do
    Logger.info("Readiness signal received", vm: name, type: :ready)
    Fusebox.VM.Instance.signal_ready(name)
    {:noreply, state}
  end

  def handle_cast({:app_ready, name}, state) do
    Logger.info("App readiness signal received", vm: name, type: :app_ready)
    Fusebox.VM.Instance.signal_app_ready(name)
    {:noreply, state}
  end
end
