defmodule Fusebox.VictoriaLogs.LogShipper do
  @moduledoc """
  GenServer that batches log entries and ships them to VictoriaLogs.

  Batches up to 100 entries or flushes every 1 second, whichever comes first.
  Ships via Task.start/1 to avoid blocking the GenServer.
  Silently drops entries when VictoriaLogs is unreachable.
  """
  use GenServer

  require Logger

  @max_batch_size 100
  @flush_interval_ms 1_000

  # Client API

  @doc "Start the LogShipper GenServer."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Push a log entry to the shipper's buffer."
  @spec push(map()) :: :ok
  def push(entry) when is_map(entry) do
    GenServer.cast(__MODULE__, {:push, entry})
  catch
    # If the GenServer isn't running, silently drop
    :exit, _ -> :ok
  end

  # Server callbacks

  @impl true
  def init(_opts) do
    schedule_flush()
    {:ok, %{buffer: [], count: 0}}
  end

  @impl true
  def handle_cast({:push, entry}, %{buffer: buffer, count: count} = state) do
    new_count = count + 1
    new_buffer = [entry | buffer]

    if new_count >= @max_batch_size do
      flush_buffer(new_buffer)
      {:noreply, %{state | buffer: [], count: 0}}
    else
      {:noreply, %{state | buffer: new_buffer, count: new_count}}
    end
  end

  @impl true
  def handle_info(:flush, %{buffer: [], count: 0} = state) do
    schedule_flush()
    {:noreply, state}
  end

  def handle_info(:flush, %{buffer: buffer} = state) do
    flush_buffer(buffer)
    schedule_flush()
    {:noreply, %{state | buffer: [], count: 0}}
  end

  defp flush_buffer([]), do: :ok

  defp flush_buffer(buffer) do
    entries = Enum.reverse(buffer)

    Task.start(fn ->
      Process.put(:victoria_logs_shipping, true)
      Fusebox.VictoriaLogs.Client.ingest(entries)
    end)
  end

  defp schedule_flush do
    Process.send_after(self(), :flush, @flush_interval_ms)
  end
end
