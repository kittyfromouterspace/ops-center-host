defmodule Fusebox.DbCheck do
  @moduledoc """
  B-47: the host agent's side of the database failover checker that runs on
  hosts serving MySQL Group Replication or Redis Sentinel.

  The control plane's reboot waves use it to fence a reboot (are the other
  members healthy?), to move the MySQL primary and the Redis master off a host
  before it reboots, and to see the host's members rejoin. The control plane
  cannot reach the checker or the Sentinels itself (they are mesh-only); this
  module asks the checker's loopback listener, the only one that takes
  actions.

  No argument arrives over RPC: every call is a fixed request to a fixed
  loopback URL (`:dbcheck_url`, default `http://127.0.0.1:8011`).

  Results: `{:ok, body}`, `{:error, :not_running}` (nothing listens: this host
  runs no failover service), `{:error, {:http, status, body}}` (a refusal), or
  `{:error, reason}`.
  """

  @default_url "http://127.0.0.1:8011"
  @timeout_ms 10_000
  @action_timeout_ms 70_000

  @doc "This host's MySQL and Redis facts (`GET /health`)."
  @spec health() :: {:ok, map()} | {:error, term()}
  def health, do: request(:health, :get, "/health", @timeout_ms)

  @doc "The local Sentinel's master and quorum check (`GET /redis/sentinel`)."
  @spec sentinel() :: {:ok, map()} | {:error, term()}
  def sentinel, do: request(:sentinel, :get, "/redis/sentinel", @timeout_ms)

  @doc "Make this host's MySQL member the group primary (`POST /mysql/promote`)."
  @spec promote_mysql() :: {:ok, map()} | {:error, term()}
  def promote_mysql, do: request(:promote_mysql, :post, "/mysql/promote", @action_timeout_ms)

  @doc "Ask the local Sentinel to fail the Redis master over (`POST /redis/failover`)."
  @spec failover_redis() :: {:ok, map()} | {:error, term()}
  def failover_redis, do: request(:failover_redis, :post, "/redis/failover", @timeout_ms)

  defp request(action, method, path, timeout) do
    opts =
      Keyword.merge(
        [
          method: method,
          url: Application.get_env(:fusebox, :dbcheck_url, @default_url) <> path,
          retry: false,
          receive_timeout: timeout
        ],
        Application.get_env(:fusebox, :dbcheck_req_options, [])
      )

    result =
      case Req.request(opts) do
        {:ok, %Req.Response{status: 200, body: body}} when is_map(body) -> {:ok, body}
        {:ok, %Req.Response{status: status, body: body}} -> {:error, {:http, status, body}}
        {:error, %Req.TransportError{reason: :econnrefused}} -> {:error, :not_running}
        {:error, reason} -> {:error, reason}
      end

    :telemetry.execute([:fusebox, :db_check, action], %{count: 1}, %{
      result: if(match?({:ok, _}, result), do: :ok, else: :error)
    })

    result
  end
end
