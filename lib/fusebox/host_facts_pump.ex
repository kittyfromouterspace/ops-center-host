defmodule Fusebox.HostFactsPump do
  @moduledoc """
  Posts the host storage facts (`Fusebox.HostFacts.collect/0`) to OpsCenter on a
  slow cadence (B-434).

  A DELIBERATELY SEPARATE process + message from `Fusebox.HeartbeatPump`:

    * the liveness heartbeat is a control-plane signal on a 10 s cadence — host
      facts are heavier, slower-changing telemetry, so they ride their own 60 s
      timer and POST to `/api/internal/host_facts`, NOT the heartbeat path;
    * isolation — a host-facts collection or POST fault can never perturb the
      liveness pump (the 2026-06-08/09 control-plane blackouts all traced to the
      heartbeat path; keep additive telemetry off it).

  Best-effort: a tick that can't collect or can't reach OpsCenter logs at debug
  and moves on. OpsCenter ignores the payload until it has the ingest endpoint
  (B-434 ops_center side), so this can ship first.

  Config: reuses the `Fusebox.HeartbeatPump` block for `endpoint` /
  `fallback_endpoint` / `token` / `server_name` (the endpoints are the same
  ops_center fc-bridge IP + HAProxy fallback, with the path swapped to
  `host_facts`); its own block carries only the interval:

      config :fusebox, Fusebox.HostFactsPump, interval_ms: 60_000
  """

  use GenServer

  require Logger

  @default_interval_ms 60_000
  @http_timeout_ms 8_000
  @host_facts_path "/api/internal/host_facts"

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, configured_interval())
    schedule_tick(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    pump_safe()
    schedule_tick(interval)
    {:noreply, state}
  end

  defp schedule_tick(ms), do: Process.send_after(self(), :tick, ms)

  defp pump_safe do
    pump()
  rescue
    e -> Logger.warning("HostFactsPump tick crashed: #{inspect(e)}")
  catch
    kind, reason -> Logger.warning("HostFactsPump tick threw: #{kind} #{inspect(reason)}")
  end

  defp pump do
    cfg = heartbeat_config()

    cond do
      blank?(cfg[:token]) ->
        Logger.debug("HostFactsPump: token not set, skipping")

      blank?(cfg[:server_name]) ->
        Logger.debug("HostFactsPump: server_name not set, skipping")

      endpoints(cfg) == [] ->
        Logger.debug("HostFactsPump: no endpoint configured, skipping")

      true ->
        # B-824: ask ops_center which units this host should report on, rather
        # than using a list compiled into this daemon. `nil` on any failure, so
        # HostFacts falls back to its built-in set — a control-plane outage must
        # not also blind the host's own reporting.
        facts = Fusebox.HostFacts.collect(watched_units: fetch_watched_units(cfg))

        if map_size(facts) == 0 do
          Logger.debug("HostFactsPump: nothing collected, skipping")
        else
          payload = %{
            kind: "host_facts",
            server_name: cfg[:server_name],
            collected_at: DateTime.utc_now() |> DateTime.to_iso8601(),
            host_facts: facts
          }

          post(endpoints(cfg), cfg[:token], Jason.encode!(payload))
        end
    end
  end

  # The host-facts endpoints are the heartbeat endpoints with their path swapped
  # to `host_facts`. The primary is the ops_center VM's fc-bridge IP (already a
  # direct, HAProxy-bypassing address); the fallback is the public HAProxy vhost.
  # B-40: the internal ops_center URLs (as the liveness pump uses) now come
  # first, so these calls stay off the public edge.
  @doc false
  @spec endpoints(keyword()) :: [String.t()]
  def endpoints(cfg) do
    configured =
      [cfg[:endpoint], cfg[:fallback_endpoint]]
      |> Enum.reject(&blank?/1)
      |> Enum.map(&swap_path/1)
      |> Enum.reject(&is_nil/1)

    # B-40: internal ops_center URLs first (local VMs, else peers' over the
    # mesh), so the facts and the watched-units fetch don't go out to the
    # public edge and back. `:internal_urls` replaces the lookup in tests.
    internal =
      Keyword.get_lazy(cfg, :internal_urls, fn ->
        Fusebox.OpsCenterUrls.internal(@host_facts_path)
      end)

    (internal ++ configured)
    |> Enum.reject(&blank?/1)
    |> Enum.uniq()
  end

  @doc "Replace the path of a heartbeat URL with the host-facts path. `nil` on an unparseable URL."
  @spec swap_path(String.t()) :: String.t() | nil
  def swap_path(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} = uri when is_binary(host) ->
        URI.to_string(%{uri | path: @host_facts_path})

      _ ->
        nil
    end
  end

  # B-824: fetch this host's declared watch-list from ops_center.
  #
  # Returns `nil` on ANY failure — unreachable, non-200, unparseable — so
  # `HostFacts.watched_units/1` falls back to its built-in set. `nil` and `[]`
  # are deliberately different: `[]` is ops_center saying "watch nothing extra
  # here", `nil` is "I could not ask". Collapsing them would let a control-plane
  # outage silently stop a host reporting its own core units, which is the
  # failure this area exists to prevent.
  #
  # One cheap GET per pump cycle (~60s). No caching: a stale watch-list is worse
  # than an extra request, and the fallback already covers the unreachable case.
  #
  # B-1063: try EVERY endpoint, exactly as the facts POST does. This used to ask
  # the primary only (`[primary | _]`) and give up on first failure — an
  # asymmetry with no justification, since both URLs are derived from the same
  # pair and the fallback exists precisely for when the primary is unavailable.
  # The cost of that asymmetry was not a missing GET: falling back to the
  # built-in watch-list silently drops every declared unit outside it, which
  # ops_center then reports as a service being DOWN on this host. So a momentary
  # blip on one endpoint manufactured a fleet-wide false "meilisearch and falco
  # are down", every minute, on 2026-09-03 — while the real incident went
  # unreported. A fallback path must not be able to invent an outage.
  defp fetch_watched_units(cfg) do
    cfg
    |> watched_units_urls()
    |> Enum.find_value(nil, &get_watched_units(&1, cfg[:token]))
  end

  defp get_watched_units(url, token) do
    headers = [{~c"authorization", ~c"Bearer #{token}"}]

    case :httpc.request(
           :get,
           {String.to_charlist(url), headers},
           [{:timeout, @http_timeout_ms}],
           []
         ) do
      {:ok, {{_, status, _}, _, body}} when status in 200..299 ->
        decode_units(body)

      other ->
        Logger.debug(
          "HostFactsPump: watched-units fetch failed at #{url} #{inspect(other)} — trying next"
        )

        nil
    end
  rescue
    e ->
      Logger.debug(
        "HostFactsPump: watched-units fetch raised #{inspect(e)} at #{url} — trying next"
      )

      nil
  end

  defp decode_units(body) do
    case body |> to_string() |> Jason.decode() do
      {:ok, %{"units" => units}} when is_list(units) ->
        Enum.filter(units, &is_binary/1)

      _ ->
        nil
    end
  end

  # Same primary+fallback endpoints as the facts POST, with the path swapped —
  # ALL of them, in order, not just the primary (B-1063).
  defp watched_units_urls(cfg) do
    Enum.map(
      endpoints(cfg),
      &String.replace(&1, @host_facts_path, "/api/internal/watched_units/#{cfg[:server_name]}")
    )
  end

  defp post(endpoints, token, body) do
    headers = [
      {~c"authorization", ~c"Bearer #{token}"},
      {~c"content-type", ~c"application/json"}
    ]

    do_post(endpoints, headers, body, [])
  end

  defp do_post([], _headers, _body, errors) do
    Logger.debug("HostFactsPump: all endpoints failed errors=#{inspect(Enum.reverse(errors))}")
    :error
  end

  defp do_post([url | rest], headers, body, errors) do
    request = {String.to_charlist(url), headers, ~c"application/json", body}

    case :httpc.request(:post, request, [{:timeout, @http_timeout_ms}], []) do
      {:ok, {{_, status, _}, _, _}} when status in 200..299 ->
        :ok

      # 404 = an authoritative answer from a healthy node that doesn't yet have
      # the host-facts route (ops_center side not deployed). Stop — not an error
      # worth retrying the fallback for.
      {:ok, {{_, 404, _}, _, _}} ->
        Logger.debug("HostFactsPump: 404 (host_facts route not present yet)")
        :ok

      {:ok, {{_, status, _}, _, _}} ->
        do_post(rest, headers, body, [{redact(url), status} | errors])

      {:error, reason} ->
        do_post(rest, headers, body, [{redact(url), reason} | errors])
    end
  end

  defp redact(url) do
    case URI.parse(url) do
      %URI{userinfo: nil} -> url
      uri -> URI.to_string(%{uri | userinfo: "***"})
    end
  end

  defp heartbeat_config, do: Application.get_env(:fusebox, Fusebox.HeartbeatPump, [])

  defp configured_interval do
    Application.get_env(:fusebox, __MODULE__, [])
    |> Keyword.get(:interval_ms, @default_interval_ms)
  end

  defp blank?(nil), do: true
  defp blank?(""), do: true
  defp blank?(_), do: false
end
