defmodule Fusebox.Health do
  @moduledoc """
  HTTP health checks for VMs and services.

  Uses Req for HTTP checks. No shelling out to curl.
  """

  require Logger

  @default_port 4000
  @default_path "/health"
  @default_timeout 10_000

  @doc """
  HTTP health check against a VM's application.

  Looks up the VM's IP and performs an HTTP GET against
  the specified port and path.

  ## Options

    * `:port` - HTTP port (default: 4000)
    * `:path` - Health check path (default: "/health")
    * `:timeout` - Request timeout in ms (default: 10_000)

  """
  @spec vm_health(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def vm_health(vm_name, opts \\ []) do
    start_time = System.monotonic_time(:microsecond)
    port = Keyword.get(opts, :port, @default_port)
    path = Keyword.get(opts, :path, @default_path)
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    ip_result =
      case Keyword.get(opts, :ip) do
        ip when is_binary(ip) and ip != "" -> {:ok, ip}
        _ -> Fusebox.VM.ip(vm_name)
      end

    with {:ok, ip} <- ip_result do
      url = "http://#{ip}:#{port}#{path}"
      result = do_http_check(url, timeout, :safe_transient)
      duration = System.monotonic_time(:microsecond) - start_time

      status =
        case result do
          {:ok, %{status: s}} -> s
          _ -> 0
        end

      :telemetry.execute([:fusebox, :health, :check], %{duration: duration}, %{
        vm: vm_name,
        status: status
      })

      result
    end
  end

  @doc """
  HTTP health check against an arbitrary URL.

  Performs a simple HTTP GET and returns the status and body.

  ## Options

    * `:timeout` - Request timeout in ms (default: 10_000)
    * `:method` - HTTP method (default: :get)

  """
  @spec http_check(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def http_check(url, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    # Req's default retries a refused/reset connection with backoff (~7s for
    # three attempts). Callers asking a one-shot liveness question pass
    # `retry: false` so a closed port answers in milliseconds (B-1550).
    do_http_check(url, timeout, Keyword.get(opts, :retry, :safe_transient))
  end

  @doc """
  HTTP PUT request against a URL with a body.

  Used for Consul service registration and similar write operations.
  """
  @spec http_put(String.t(), String.t() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def http_put(url, body, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    body_str =
      case body do
        b when is_binary(b) -> b
        b when is_map(b) -> Jason.encode!(b)
      end

    case Req.put(url,
           body: body_str,
           headers: %{"content-type" => "application/json"},
           receive_timeout: timeout,
           connect_options: [timeout: timeout]
         ) do
      {:ok, %Req.Response{status: status, body: resp_body}} when status in 200..299 ->
        {:ok, %{status: status, body: resp_body}}

      {:ok, %Req.Response{status: status, body: resp_body}} ->
        {:error, {:http_error, status, resp_body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Simple ping check. Returns :ok if the service is running."
  @spec ping() :: :ok
  def ping, do: :ok

  # Private helpers

  defp do_http_check(url, timeout, retry) do
    # MCP StreamableHTTP endpoints require Accept header with text/event-stream.
    # Include it so health checks against /mcp endpoints succeed.
    headers = %{"Accept" => "text/event-stream, */*"}

    case Req.get(url,
           receive_timeout: timeout,
           connect_options: [timeout: timeout],
           headers: headers,
           retry: retry
         ) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, %{status: status, body: body, healthy: true}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:ok, %{status: status, body: body, healthy: false}}

      {:error, %Req.TransportError{reason: reason}} ->
        {:error, {:connect_failed, reason}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
