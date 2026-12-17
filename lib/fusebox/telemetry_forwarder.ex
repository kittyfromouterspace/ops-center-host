defmodule Fusebox.TelemetryForwarder do
  @moduledoc """
  Forwards locally-emitted [:fusebox, *] telemetry events to OpsCenter's
  POST /api/internal/telemetry endpoint (B-005, monitoring proposal §10).

  The telemetry handler callback must not block, so events are cast to this
  GenServer and batched. Every @flush_interval_ms (or when the buffer hits
  @max_buffer) the batch is POSTed to OpsCenter.

  Skips silently when OPS_CENTER_URL / OPS_CENTER_INTERNAL_TOKEN are not set
  (local dev, test) — same pattern as HeartbeatPump and Security.Reporter.
  """

  use GenServer

  require Logger

  @flush_interval_ms 5_000
  @max_buffer 100
  @telemetry_path "/api/internal/telemetry"

  @forwarded_events [
    [:fusebox, :vm, :start],
    # B-445 §A: per-sub-step timings inside start_vm_for_version. ~6 extra
    # events per VM start, batched with everything else on the 5s flush — a
    # rounding error against @max_buffer 100.
    [:fusebox, :vm, :start_step],
    # B-445 §C9: the decomposition of start_app, which §A measured at ~85% of
    # swap_start_new. 6 more events per VM start, same 5s batched flush.
    [:fusebox, :vm, :start_app_step],
    [:fusebox, :vm, :stop],
    [:fusebox, :deploy, :step],
    [:fusebox, :host, :resources],
    [:fusebox, :rpc, :call],
    # B-094: snapshot published → ops_center records the IndexArtifact + presence.
    [:fusebox, :meilisearch_snapshot, :published],
    # B-979: an HAProxy write that the running process did not take. Rare by
    # construction and therefore cheap; the whole point is that it stops being
    # something only this host's journal knows. Note the reflexive hazard: when
    # the drifted backend IS `be_ops_center`, this POST travels through the very
    # thing that is broken — which is why `HAProxy.emit_drift/4` also relays the
    # event to the peer fusebox over the mesh, so it arrives from a working edge.
    [:fusebox, :haproxy, :write_did_not_take],
    # B-979: this host can no longer read its own HAProxy runtime socket, so it
    # can no longer tell a converged edge from a broken one. Not an outage; a
    # loss of the ability to detect one.
    [:fusebox, :haproxy, :verify_unavailable]
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    attach_handlers()
    schedule_flush()
    {:ok, %{buffer: []}}
  end

  @impl true
  def terminate(_reason, _state) do
    detach_handlers()
    :ok
  end

  @impl true
  def handle_cast({:event, event, measurements, metadata}, %{buffer: buf} = state) do
    entry = %{
      event_name: Enum.map(event, &Atom.to_string/1),
      measurements: serialize_map(measurements),
      metadata: serialize_metadata(metadata)
    }

    new_buf = [entry | buf]

    if length(new_buf) >= @max_buffer do
      do_flush(new_buf)
      {:noreply, %{state | buffer: []}}
    else
      {:noreply, %{state | buffer: new_buf}}
    end
  end

  @impl true
  def handle_info(:flush, %{buffer: []} = state) do
    schedule_flush()
    {:noreply, state}
  end

  def handle_info(:flush, %{buffer: buf} = state) do
    do_flush(buf)
    schedule_flush()
    {:noreply, %{state | buffer: []}}
  end

  # Called synchronously by :telemetry — must not block. Cast to self.
  def handle_telemetry(event, measurements, metadata, _config) do
    GenServer.cast(__MODULE__, {:event, event, measurements, metadata})
  end

  ## Private

  defp attach_handlers do
    Enum.each(@forwarded_events, fn event ->
      case :telemetry.attach(handler_id(event), event, &__MODULE__.handle_telemetry/4, nil) do
        :ok -> :ok
        {:error, :already_exists} -> :ok
      end
    end)
  end

  defp detach_handlers do
    Enum.each(@forwarded_events, fn event ->
      :telemetry.detach(handler_id(event))
    end)
  end

  defp handler_id(event), do: {__MODULE__, event}

  defp schedule_flush do
    Process.send_after(self(), :flush, @flush_interval_ms)
  end

  defp do_flush(events) do
    url = ops_center_url()
    token = internal_api_token()

    if blank?(url) or blank?(token) do
      :ok
    else
      payload = Jason.encode!(%{events: Enum.reverse(events)})

      headers = [
        {"authorization", "Bearer #{token}"},
        {"content-type", "application/json"}
      ]

      # B-982: try each ops_center VM on THIS host directly first (the B-142
      # bypass), and only then the vhost. Posting exclusively through the vhost
      # meant this forwarder shared a fate with the backend it is often
      # reporting on: on 2026-08-07 host5 logged 58 consecutive
      # `OpsCenter returned 503` here, and the `write_did_not_take` event that
      # described the very fault was among the payloads that could not get out.
      urls =
        Fusebox.HeartbeatPump.direct_ops_center_urls(@telemetry_path) ++
          ["#{url}#{@telemetry_path}"]

      post_first_success(urls, headers, payload, length(events), [])
    end
  rescue
    e -> Logger.warning("TelemetryForwarder.do_flush crashed: #{inspect(e)}")
  end

  # POST to each candidate in order until one accepts, mirroring
  # `HeartbeatPump.do_post/5`. Only the exhausted case logs, so an ordinary
  # bypass hit is silent and a genuine outage still says so once per flush
  # (rather than the per-candidate spam a naive loop would produce).
  defp post_first_success([], _headers, _payload, event_count, errors) do
    Logger.warning(
      "TelemetryForwarder: all endpoints failed errors=#{inspect(Enum.reverse(errors))}",
      event_count: event_count
    )
  end

  defp post_first_success([url | rest], headers, payload, event_count, errors) do
    case Req.post(url, headers: headers, body: payload, receive_timeout: 5_000) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status}} ->
        post_first_success(rest, headers, payload, event_count, [{url, status} | errors])

      {:error, reason} ->
        post_first_success(rest, headers, payload, event_count, [{url, reason} | errors])
    end
  end

  # Serialize a measurements/metadata map: atom keys → strings, atom values →
  # strings. OpsCenter's TelemetryHandler accepts both forms after JSON
  # round-trip (see B-005 string/atom fix).
  defp serialize_map(m) when is_map(m) do
    Map.new(m, fn {k, v} ->
      {stringify_key(k), serialize_value(v)}
    end)
  end

  @doc false
  # Public for tests: the JSON shape of forwarded metadata is a wire contract
  # with ops_center's TelemetryHandler (lists must stay arrays — see the
  # serialize_value list clause).
  def serialize_metadata(metadata) when is_map(metadata) do
    base = %{"emitted_at" => DateTime.to_iso8601(DateTime.utc_now())}

    Enum.reduce(metadata, base, fn {k, v}, acc ->
      Map.put(acc, stringify_key(k), serialize_value(v))
    end)
  end

  defp stringify_key(k) when is_atom(k), do: Atom.to_string(k)
  defp stringify_key(k), do: k

  defp serialize_value(v) when is_atom(v), do: Atom.to_string(v)
  defp serialize_value(%DateTime{} = v), do: DateTime.to_iso8601(v)
  defp serialize_value(v) when is_binary(v) or is_number(v) or is_boolean(v), do: v
  # Lists survive as JSON arrays (element-wise serialized). Without this clause
  # they fell through to inspect/1 — `peers_ok_nodes: [:"fusebox@…"]` arrived at
  # ops_center as the string "[\"fusebox@…\"]" and the B-094 snapshot peer
  # presence was silently dropped (2026-06-07).
  defp serialize_value(v) when is_list(v), do: Enum.map(v, &serialize_value/1)
  defp serialize_value(v), do: inspect(v)

  defp ops_center_url do
    Application.get_env(:fusebox, :ops_center_url) ||
      System.get_env("OPS_CENTER_URL") ||
      derive_from_heartbeat_url()
  end

  defp derive_from_heartbeat_url do
    url = System.get_env("OPS_CENTER_HEARTBEAT_URL") || ""

    cond do
      String.ends_with?(url, "/api/internal/heartbeat") ->
        String.replace_suffix(url, "/api/internal/heartbeat", "")

      String.ends_with?(url, "/heartbeat") ->
        String.replace_suffix(url, "/heartbeat", "")

      true ->
        ""
    end
  end

  defp internal_api_token do
    Application.get_env(:fusebox, :internal_api_token) ||
      System.get_env("OPS_CENTER_INTERNAL_TOKEN") ||
      System.get_env("INTERNAL_API_TOKEN") ||
      ""
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
