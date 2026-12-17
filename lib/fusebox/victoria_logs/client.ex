defmodule Fusebox.VictoriaLogs.Client do
  @moduledoc """
  HTTP client for VictoriaLogs ingest via Req.

  Connects to the local VictoriaLogs instance. Suppresses repeated
  connection errors via :persistent_term to avoid log storms when
  VictoriaLogs is temporarily unavailable.
  """

  require Logger

  @error_suppress_key {__MODULE__, :error_suppressed}
  @suppress_duration_ms 60_000

  @doc """
  Ingest log entries into VictoriaLogs.

  Entries are sent as newline-delimited JSON to the insert endpoint.
  Connection errors are suppressed for 60s to avoid log storms.
  """
  @spec ingest([map()]) :: :ok | {:error, term()}
  def ingest([]), do: :ok

  def ingest(entries) when is_list(entries) do
    url = base_url() <> "/insert/jsonline"

    body =
      entries
      |> Enum.map(&Jason.encode!/1)
      |> Enum.join("\n")

    case Req.post(url, body: body, headers: [{"content-type", "application/stream+json"}]) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        clear_error_suppression()
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        maybe_log_error("VictoriaLogs ingest failed: HTTP #{status} - #{inspect(body)}")
        {:error, {:http_error, status}}

      {:error, reason} ->
        maybe_log_error("VictoriaLogs connection failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp base_url do
    config = Application.get_env(:fusebox, __MODULE__, [])
    Keyword.get(config, :url, "http://127.0.0.1:9428")
  end

  defp maybe_log_error(message) do
    now = System.monotonic_time(:millisecond)

    case safe_get_persistent_term() do
      {:ok, last_logged} when now - last_logged < @suppress_duration_ms ->
        :ok

      _ ->
        :persistent_term.put(@error_suppress_key, now)
        Logger.warning(message)
    end
  end

  defp clear_error_suppression do
    try do
      :persistent_term.erase(@error_suppress_key)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  defp safe_get_persistent_term do
    {:ok, :persistent_term.get(@error_suppress_key)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
