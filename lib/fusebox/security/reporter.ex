defmodule Fusebox.Security.Reporter do
  @moduledoc """
  Sends batched security events to OpsCenter.

  POSTs to /api/internal/security/events with Bearer token auth.
  Uses the same HTTP pattern as HeartbeatPump. Without an internal API token
  nothing is sent: both calls return `{:error, :missing_token}` and
  `Fusebox.InternalToken` logs one warning; without an OpsCenter URL they
  return `{:error, :missing_url}`.
  """

  require Logger

  alias Fusebox.Security.Event

  @max_retries 3
  @base_backoff_ms 500

  @spec send_batch([Event.t()]) :: :ok | {:error, term()}
  def send_batch([]), do: :ok

  def send_batch(events) when is_list(events) do
    case Fusebox.InternalToken.fetch("Fusebox.Security.Reporter") do
      {:ok, token} ->
        payload = %{
          events: Enum.map(events, &Event.to_json/1),
          host: hostname(),
          node: to_string(node()),
          batch_size: length(events)
        }

        with_url(fn -> send_with_retry(payload, token, 0) end)

      :missing ->
        {:error, :missing_token}
    end
  end

  defp send_with_retry(payload, _token, attempt) when attempt >= @max_retries do
    Logger.error(
      "Fusebox.Security.Reporter: max retries reached, dropping #{payload.batch_size} events"
    )

    {:error, :max_retries}
  end

  defp send_with_retry(payload, token, attempt) do
    case do_post(payload, token) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Fusebox.Security.Reporter: send failed (attempt #{attempt + 1}/#{@max_retries})",
          reason: inspect(reason)
        )

        backoff = (@base_backoff_ms * :math.pow(2, attempt)) |> round()
        Process.sleep(backoff)
        send_with_retry(payload, token, attempt + 1)
    end
  end

  # B-40: internal ops_center URLs first, the configured URL last.
  defp do_post(payload, token) do
    "/api/internal/security/events"
    |> Fusebox.OpsCenterUrls.candidates([ops_center_url()])
    |> Fusebox.OpsCenterUrls.post_first(&post_events(&1, payload, token))
  end

  defp post_events(url, payload, token) do
    headers = [
      {"authorization", "Bearer #{token}"},
      {"content-type", "application/json"}
    ]

    body = Jason.encode!(payload)

    case Req.post(url, headers: headers, body: body, receive_timeout: 5_000) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        Logger.warning("Fusebox.Security.Reporter: OpsCenter returned #{status}",
          body: inspect(resp_body)
        )

        {:error, {:http_error, status}}

      {:error, exception} ->
        {:error, exception}
    end
  end

  # The configured OpsCenter base URL, or nil. No hard-coded fallback: a
  # host without one skips the request rather than guessing an address.
  defp ops_center_url do
    heartbeat_base =
      case System.get_env("OPS_CENTER_HEARTBEAT_URL") do
        url when is_binary(url) and url != "" ->
          url
          |> String.replace_suffix("/api/internal/heartbeat", "")
          |> String.replace_suffix("/heartbeat", "")

        _ ->
          nil
      end

    [
      Application.get_env(:fusebox, :ops_center_url),
      System.get_env("OPS_CENTER_URL"),
      heartbeat_base
    ]
    |> Enum.find(&(is_binary(&1) and &1 != ""))
  end

  # B-106: identify this host by its canonical name (SERVER_NAME — the same
  # value HeartbeatPump uses), not the OS hostname. OpsCenter's
  # present_on_servers / security pipelines key on servers.name
  # (`host1`/`host2`); posting the OS hostname (`opscenter1`) created a
  # second vocabulary that the inventory reconciler then stripped on every
  # pass (the 2026-06-07 strip-churn). Fall back to the OS hostname only if
  # SERVER_NAME is unset (dev / misconfig).
  defp hostname do
    case System.get_env("SERVER_NAME") do
      name when is_binary(name) and name != "" ->
        name

      _ ->
        :inet.gethostname() |> elem(1) |> to_string()
    end
  end

  # A host with no configured URL can still reach an internal ops_center VM (B-40).
  defp with_url(fun) do
    if ops_center_url() || Fusebox.OpsCenterUrls.internal("/") != [],
      do: fun.(),
      else: {:error, :missing_url}
  end

  @spec send_inventory([map()]) :: :ok | {:error, term()}
  def send_inventory(artifacts) when is_list(artifacts) do
    case Fusebox.InternalToken.fetch("Reporter.send_inventory") do
      {:ok, token} -> with_url(fn -> post_inventory(artifacts, token) end)
      :missing -> {:error, :missing_token}
    end
  end

  defp post_inventory(artifacts, token) do
    payload = %{
      host: hostname(),
      node: to_string(node()),
      artifacts: artifacts
    }

    "/api/internal/artifacts/inventory"
    |> Fusebox.OpsCenterUrls.candidates([ops_center_url()])
    |> Fusebox.OpsCenterUrls.post_first(&post_inventory_to(&1, payload, token))
  end

  defp post_inventory_to(url, payload, token) do
    headers = [
      {"authorization", "Bearer #{token}"},
      {"content-type", "application/json"}
    ]

    body = Jason.encode!(payload)

    case Req.post(url, headers: headers, body: body, receive_timeout: 10_000) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status}} ->
        Logger.warning("Reporter.send_inventory: OpsCenter returned #{status}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        Logger.warning("Reporter.send_inventory: failed #{inspect(reason)}")
        {:error, reason}
    end
  end
end
