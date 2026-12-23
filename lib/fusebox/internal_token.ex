defmodule Fusebox.InternalToken do
  @moduledoc """
  The bearer fusebox sends to OpsCenter's internal API (telemetry, security
  events, artifact inventory).

  Read from `config :fusebox, :internal_api_token`, then
  `OPS_CENTER_INTERNAL_TOKEN`, then `INTERNAL_API_TOKEN`. A blank value is
  missing: callers skip the request instead of sending `Bearer ` with an
  empty token, and the first miss logs one warning per node lifetime, so a
  misconfigured host says so without a line per request.
  """

  require Logger

  @warned_key {__MODULE__, :warned}

  @spec fetch(String.t()) :: {:ok, String.t()} | :missing
  def fetch(caller) do
    case token() do
      token when is_binary(token) and token != "" ->
        {:ok, token}

      _ ->
        warn_once(caller)
        :missing
    end
  end

  @doc false
  # For tests: forget that the warning was logged.
  def reset_warning, do: :persistent_term.erase(@warned_key)

  defp token do
    Application.get_env(:fusebox, :internal_api_token) ||
      System.get_env("OPS_CENTER_INTERNAL_TOKEN") ||
      System.get_env("INTERNAL_API_TOKEN")
  end

  defp warn_once(caller) do
    unless :persistent_term.get(@warned_key, false) do
      :persistent_term.put(@warned_key, true)

      Logger.warning(
        "#{caller}: no internal API token is set (OPS_CENTER_INTERNAL_TOKEN / INTERNAL_API_TOKEN); " <>
          "requests to OpsCenter are skipped"
      )
    end
  end
end
