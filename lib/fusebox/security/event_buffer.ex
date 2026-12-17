defmodule Fusebox.Security.EventBuffer do
  @moduledoc """
  Buffers security events from Falco and PeriodicScanner.

  Deduplicates same rule + key within configurable windows:
  - CRITICAL: 60s
  - WARNING: 300s
  - INFO: no dedup

  Flushes batched events to OpsCenter every 5 seconds.
  Forwards all events to VictoriaLogs for forensic retention.
  """

  use GenServer

  require Logger

  alias Fusebox.Security.Event
  alias Fusebox.Security.Reporter

  @flush_interval_ms 5_000
  @inventory_interval_ms 300_000
  @critical_dedup_ms 60_000
  @warning_dedup_ms 300_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def ingest(%Event{} = event) do
    GenServer.cast(__MODULE__, {:ingest, event})
  end

  @impl true
  def init(_opts) do
    schedule_flush()
    schedule_inventory()
    {:ok, %{buffer: [], dedup: %{}}}
  end

  @impl true
  def handle_cast({:ingest, %Event{} = event}, state) do
    dedup_key = {event.rule, dedup_identity(event)}

    if deduplicated?(dedup_key, event.severity, state.dedup) do
      {:noreply, state}
    else
      forward_to_victorialogs(event)

      new_dedup =
        Map.put(state.dedup, dedup_key, %{
          at: System.monotonic_time(:millisecond),
          severity: event.severity
        })

      {:noreply, %{state | buffer: [event | state.buffer], dedup: new_dedup}}
    end
  end

  @impl true
  def handle_info(:flush, state) do
    case state.buffer do
      [] ->
        schedule_flush()
        {:noreply, state}

      events ->
        Reporter.send_batch(Enum.reverse(events))

        :telemetry.execute(
          [:fusebox, :security, :event_buffer_flush],
          %{count: length(events)},
          %{node: node()}
        )

        schedule_flush()
        {:noreply, %{state | buffer: [], dedup: prune_dedup(state.dedup)}}
    end
  end

  def handle_info(:send_inventory, state) do
    artifacts = Fusebox.Security.ArtifactScanner.inventory()

    if artifacts != [] do
      Reporter.send_inventory(artifacts)
    end

    schedule_inventory()
    {:noreply, state}
  end

  defp dedup_identity(%Event{source: :falco, metadata: %{"falco_output_fields" => fields}}) do
    {fields["proc.exe"], fields["fd.name"]}
  end

  defp dedup_identity(%Event{metadata: meta}) do
    {meta["path"], meta["pid"]}
  end

  defp deduplicated?(dedup_key, severity, dedup) do
    case Map.get(dedup, dedup_key) do
      nil ->
        false

      %{at: at, severity: ^severity} ->
        window = dedup_window(severity)
        System.monotonic_time(:millisecond) - at < window

      _ ->
        false
    end
  end

  defp dedup_window(:critical), do: @critical_dedup_ms
  defp dedup_window(:warning), do: @warning_dedup_ms
  defp dedup_window(:info), do: 0

  defp prune_dedup(dedup) do
    now = System.monotonic_time(:millisecond)
    max_window = @warning_dedup_ms

    for {_key, %{at: at}} = entry <- dedup,
        now - at < max_window,
        into: %{},
        do: entry
  end

  defp forward_to_victorialogs(%Event{} = event) do
    :telemetry.execute(
      [:fusebox, :security, :event_victorialogs],
      %{},
      Event.to_json(event)
    )
  rescue
    _ -> :ok
  end

  defp schedule_flush do
    Process.send_after(self(), :flush, @flush_interval_ms)
  end

  defp schedule_inventory do
    Process.send_after(self(), :send_inventory, @inventory_interval_ms)
  end
end
