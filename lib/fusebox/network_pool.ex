defmodule Fusebox.NetworkPool do
  @moduledoc """
  Client for OpsCenter's network pool API.

  Fetches the IP pool for a (project, server) pair and computes
  a hash-derived VM IP. Used as a fallback when the actuator
  doesn't pass an explicit :ip opt.

  The primary path is the OpsCenter actuator computing the IP
  and passing it via opts — this module exists so that manual
  operator actions (e.g., `fusebox-ctl start`) can also get
  deterministic IPs without the actuator in the loop.
  """

  require Logger

  @pool_cache_ttl_ms 60_000

  @spec resolve_ip(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def resolve_ip(slug, server_name, artifact_hash) do
    case cached_or_fetch_pool(slug, server_name) do
      {:ok, %{base_ip: base_ip, pool_size: pool_size}} ->
        {:ok, derive_ip(base_ip, pool_size, artifact_hash)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec derive_ip(String.t(), pos_integer(), String.t()) :: String.t()
  def derive_ip(base_ip, pool_size, artifact_hash)
      when is_binary(base_ip) and is_integer(pool_size) and pool_size > 0 do
    offset = 1 + rem(:erlang.phash2(artifact_hash), pool_size)

    [a, b, c, d] = base_ip |> String.split(".") |> Enum.map(&String.to_integer/1)
    new_last = d + offset
    carry = div(new_last, 256)
    final_last = rem(new_last, 256)
    final_c = c + carry
    "#{a}.#{b}.#{final_c}.#{final_last}"
  end

  defp cached_or_fetch_pool(slug, server_name) do
    key = {:network_pool, slug, server_name}

    case :persistent_term.get(key, nil) do
      %{expires_at: expires_at, pool: pool} ->
        if expires_at > System.monotonic_time(:millisecond) do
          {:ok, pool}
        else
          fetch_pool(slug, server_name)
        end

      _ ->
        fetch_pool(slug, server_name)
    end
  end

  defp fetch_pool(slug, server_name) do
    endpoint = heartbeat_endpoint()
    token = heartbeat_token()

    if is_nil(endpoint) or is_nil(token) do
      {:error, :not_configured}
    else
      base = String.replace_trailing(endpoint, "/api/internal/heartbeat", "")
      url = "#{base}api/internal/network-pools/#{slug}/#{server_name}"

      headers = [{~c"authorization", ~c"Bearer #{token}"}, {~c"accept", ~c"application/json"}]

      request = {String.to_charlist(url), headers, ~c"", []}

      case :httpc.request(:get, request, [{:timeout, 5_000}], []) do
        {:ok, {{_, 200, _}, _, body}} ->
          case Jason.decode(body) do
            {:ok, %{"base_ip" => base_ip, "pool_size" => pool_size}} ->
              pool = %{base_ip: base_ip, pool_size: pool_size}
              cache_pool(slug, server_name, pool)
              {:ok, pool}

            {:error, _} = err ->
              err
          end

        {:ok, {{_, 404, _}, _, _}} ->
          {:error, :no_pool}

        {:ok, {{_, status, _}, _, _}} ->
          {:error, {:http_error, status}}

        {:error, reason} ->
          {:error, {:http_failed, reason}}
      end
    end
  end

  defp cache_pool(slug, server_name, pool) do
    key = {:network_pool, slug, server_name}

    entry = %{
      pool: pool,
      expires_at: System.monotonic_time(:millisecond) + @pool_cache_ttl_ms
    }

    :persistent_term.put(key, entry)
  end

  defp heartbeat_endpoint do
    Application.get_env(:fusebox, Fusebox.HeartbeatPump, [])[:endpoint]
  end

  defp heartbeat_token do
    Application.get_env(:fusebox, Fusebox.HeartbeatPump, [])[:token]
  end
end
