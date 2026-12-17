defmodule Fusebox.Consul do
  @moduledoc """
  Consul service registration via the local Consul agent.

  Each Fusebox node talks to its co-located Consul agent on the mgmt VXLAN.
  The Consul address is derived from the Fusebox node's own IP (e.g.
  `fusebox@10.10.100.1` → `http://10.10.100.1:8500`).

  Uses Req directly — no shelling out to curl.
  """

  require Logger

  @consul_port 8500
  @timeout 5_000

  @doc """
  Register a service with the local Consul agent.

  `service_def` is a map matching the Consul service registration API:
  https://developer.hashicorp.com/consul/api-docs/agent/service#register-service

  ## Example

      Fusebox.Consul.register_service(%{
        "ID" => "ops_center-host1",
        "Name" => "ops_center",
        "Address" => "172.20.1.12",
        "Port" => 4000,
        "Tags" => ["traefik.enable=true", ...],
        "Checks" => [%{"TCP" => "172.20.1.12:4000", "Interval" => "10s"}]
      })

  """
  @spec register_service(map()) :: :ok | {:error, term()}
  def register_service(service_def) do
    url = "#{base_url()}/v1/agent/service/register"

    Logger.info("Registering Consul service",
      service_id: service_def["ID"],
      service_name: service_def["Name"],
      consul_url: url
    )

    case Req.put(url,
           json: service_def,
           receive_timeout: @timeout,
           connect_options: [timeout: @timeout]
         ) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        Logger.info("Consul service registered", service_id: service_def["ID"])
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        Logger.error("Consul registration failed",
          service_id: service_def["ID"],
          status: status,
          body: inspect(body)
        )

        {:error, {:http_error, status, body}}

      {:error, reason} ->
        Logger.error("Consul registration error",
          service_id: service_def["ID"],
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  @doc """
  Deregister a service from the local Consul agent.
  """
  @spec deregister_service(String.t()) :: :ok | {:error, term()}
  def deregister_service(service_id) do
    url = "#{base_url()}/v1/agent/service/deregister/#{service_id}"

    case Req.put(url,
           receive_timeout: @timeout,
           connect_options: [timeout: @timeout]
         ) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        :ok

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns the base URL for the local Consul agent, derived from this
  Fusebox node's mgmt VXLAN IP.
  """
  @spec base_url() :: String.t()
  def base_url do
    "http://#{mgmt_ip()}:#{@consul_port}"
  end

  defp mgmt_ip do
    case node() do
      :nonode@nohost ->
        "127.0.0.1"

      node_name ->
        node_name
        |> Atom.to_string()
        |> String.split("@")
        |> List.last()
    end
  end
end
