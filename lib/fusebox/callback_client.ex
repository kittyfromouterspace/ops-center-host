defmodule Fusebox.CallbackClient do
  @moduledoc """
  HTTP client for pushing deployment log lines and status updates back
  to OpsCenter during orchestrated deploys.

  Uses OTP's built-in `:httpc` to avoid external dependencies.

  All functions are fire-and-forget: HTTP errors are logged as warnings
  but never crash the calling pipeline.
  """

  require Logger

  @timeout 5_000

  @doc """
  Push log lines to OpsCenter for the given deployment.

  Lines can be a single string or a list of strings (joined with newlines).
  """
  @spec push_log(String.t(), String.t(), String.t() | nil, String.t() | [String.t()]) :: :ok
  def push_log(callback_url, deployment_id, token, log_lines) do
    lines = if is_list(log_lines), do: Enum.join(log_lines, "\n"), else: log_lines
    url = "#{callback_url}/api/internal/deployments/#{deployment_id}/log"
    body = Jason.encode!(%{lines: lines})

    do_post(url, body, token)
    :ok
  rescue
    e ->
      Logger.warning("CallbackClient.push_log error: #{inspect(e)}")
      :ok
  end

  @doc """
  Push a status update to OpsCenter for the given deployment.

  Valid statuses: "building", "deploying", "completed", "failed".
  Terminal statuses ("completed", "failed") are retried up to 5 times.
  """
  @spec push_status(String.t(), String.t(), String.t() | nil, String.t(), String.t() | nil) :: :ok
  def push_status(callback_url, deployment_id, token, status, error_message \\ nil) do
    status_str = to_string(status)

    if status_str in ["completed", "failed"] do
      push_status_with_retry(callback_url, deployment_id, token, status_str, error_message, 5)
    else
      do_push_status(callback_url, deployment_id, token, status_str, error_message)
    end

    :ok
  end

  @doc """
  Push a telemetry event to OpsCenter for the given deployment.

  Events track step-level progress with timing data.
  Fire-and-forget: errors are logged but never crash the pipeline.
  """
  @spec push_telemetry(String.t(), String.t(), String.t() | nil, map()) :: :ok
  def push_telemetry(callback_url, deployment_id, token, event) do
    url = "#{callback_url}/api/internal/deployments/#{deployment_id}/telemetry"
    body = Jason.encode!(event)

    do_post(url, body, token)
    :ok
  rescue
    e ->
      Logger.warning("CallbackClient.push_telemetry error: #{inspect(e)}")
      :ok
  end

  # -- Private --

  defp push_status_with_retry(_url, _id, _token, _status, _error, 0) do
    Logger.error(
      "CallbackClient: push_status exhausted all retries — deployment status may be stale"
    )
  end

  defp push_status_with_retry(callback_url, deployment_id, token, status, error_message, retries) do
    case do_push_status(callback_url, deployment_id, token, status, error_message) do
      :ok ->
        :ok

      :failed ->
        wait = (6 - retries) * 3_000
        Logger.info("CallbackClient: retry in #{div(wait, 1000)}s (#{retries - 1} left)")
        Process.sleep(wait)

        push_status_with_retry(
          callback_url,
          deployment_id,
          token,
          status,
          error_message,
          retries - 1
        )
    end
  end

  defp do_push_status(callback_url, deployment_id, token, status_str, error_message) do
    url = "#{callback_url}/api/internal/deployments/#{deployment_id}/status"
    body = Jason.encode!(%{status: status_str, error_message: error_message})

    case do_post(url, body, token) do
      {:ok, status} when status in 200..299 -> :ok
      _ -> :failed
    end
  end

  defp do_post(url, body, token) do
    # Ensure :inets is started (for :httpc)
    :inets.start()

    headers =
      if token && token != "" do
        [{~c"content-type", ~c"application/json"}, {~c"authorization", ~c"Bearer #{token}"}]
      else
        [{~c"content-type", ~c"application/json"}]
      end

    case :httpc.request(
           :post,
           {String.to_charlist(url), headers, ~c"application/json", String.to_charlist(body)},
           [{:timeout, @timeout}, {:connect_timeout, @timeout}],
           []
         ) do
      {:ok, {{_, status, _}, _, _}} ->
        {:ok, status}

      {:error, reason} ->
        Logger.warning("CallbackClient HTTP error: #{inspect(reason)}")
        {:error, reason}
    end
  rescue
    e ->
      Logger.warning("CallbackClient error: #{inspect(e)}")
      {:error, e}
  end
end
