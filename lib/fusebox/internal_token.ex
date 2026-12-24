defmodule Fusebox.InternalToken do
  @moduledoc """
  The bearer fusebox sends to OpsCenter's internal API (telemetry, security
  events, artifact inventory).

  B-39: the host's own grant (`OPS_CENTER_HOST_GRANT`) when it is set, else
  the shared bearer from `config :fusebox, :internal_api_token`, then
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

  @doc """
  B-39: the token for the heartbeat and host-facts pumps: the host's own
  grant (`OPS_CENTER_HOST_GRANT`), else the shared `OPS_CENTER_INTERNAL_TOKEN`.
  """
  @spec pump_token() :: String.t() | nil
  def pump_token, do: host_grant() || present(System.get_env("OPS_CENTER_INTERNAL_TOKEN"))

  # B-39: the host's own grant first; the shared bearer only as the fallback.
  defp token do
    host_grant() ||
      Application.get_env(:fusebox, :internal_api_token) ||
      System.get_env("OPS_CENTER_INTERNAL_TOKEN") ||
      System.get_env("INTERNAL_API_TOKEN")
  end

  defp host_grant, do: present(System.get_env("OPS_CENTER_HOST_GRANT"))

  defp present(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp present(_), do: nil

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
