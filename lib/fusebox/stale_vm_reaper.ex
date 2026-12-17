defmodule Fusebox.StaleVmReaper do
  @moduledoc """
  Periodic defense-in-depth cleanup of stale VMs, old images, and dead instance directories.

  Runs every 5 minutes and:
  1. Stops duplicate VMs where multiple versions of the same project are running
  2. Removes old VM images (keeps the most recent 5 per project)
  3. Removes dead instance directories (no running VM, older than 1 hour)

  This catches VMs and artifacts that the deploy pipeline failed to clean up —
  e.g., due to transient RPC errors, timeouts, or crashes during the stop_old step.

  Delegates to `Fusebox.Cleanup.run/1` for all cleanup logic.
  """
  use GenServer

  require Logger

  @interval :timer.minutes(5)
  @initial_delay :timer.minutes(2)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Process.send_after(self(), :reap, @initial_delay)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:reap, state) do
    %{reaped_vms: reaped, removed_images: images, removed_instances: instances} =
      result = elem(Fusebox.Cleanup.run(), 1)

    goldens = Map.get(result, :removed_goldens, [])

    if reaped != [] or images != [] or instances != [] or goldens != [] do
      Logger.info(
        "StaleVmReaper: stopped #{length(reaped)} stale VM(s), " <>
          "removed #{length(images)} old image(s), " <>
          "removed #{length(instances)} dead instance(s), " <>
          "gc'd #{length(goldens)} orphan golden(s)"
      )
    end

    Process.send_after(self(), :reap, @interval)
    {:noreply, state}
  end
end
