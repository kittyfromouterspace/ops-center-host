defmodule Fusebox.Traefik do
  @moduledoc """
  Traefik dynamic configuration via file provider.

  Writes per-service YAML config files to `/etc/traefik/dynamic/`.
  Traefik watches this directory via inotify and picks up changes instantly.

  Replaces Consul Catalog as the service discovery mechanism — Fusebox
  is the source of truth for VM state and writes routing config directly.

  Supports multi-backend load balancing with health-check-based failover.
  When multiple backend URLs are provided (local VM + peer via WireGuard DNAT),
  Traefik health checks each backend and routes only to healthy ones.
  """

  require Logger

  @dynamic_dir "/etc/traefik/dynamic"

  @doc """
  Register a service by writing a Traefik dynamic config file.

  ## Options

    * `id` — Unique service identifier (e.g. `"ops_center-host1"`)
    * `name` — Service name, used as router/service name in Traefik
    * `address` — IP address of the service (e.g. `"172.20.1.12"`)
    * `port` — Port the service listens on (e.g. `4000`)
    * `servers` — List of backend URLs (e.g. `["http://172.20.1.12:4000", "http://10.0.2.1:4020"]`).
      When provided, `address` and `port` are ignored. This enables multi-backend
      load balancing with health-check-based failover.
    * `domains` — List of domain names for Host rule
    * `tls` — Whether to enable TLS (default: `true`)
    * `entrypoints` — Traefik entrypoints (default: `["web", "websecure"]`)
    * `health_check` — Optional health check config map with `path`, `interval`, and `timeout`

  ## Examples

      # Single backend (legacy — builds URL from address + port)
      Fusebox.Traefik.register_service(%{
        id: "ops_center-host1",
        name: "ops_center",
        address: "172.20.1.12",
        port: 4000,
        domains: ["ops-center.example.com"],
        tls: true
      })

      # Multi-backend with health-check failover
      Fusebox.Traefik.register_service(%{
        id: "wiki-host1",
        name: "wiki",
        servers: ["http://10.1.1.20:4000", "http://10.0.2.1:4020"],
        domains: ["wiki.example.com"],
        tls: true,
        health_check: %{path: "/health", interval: "5s", timeout: "3s"}
      })

  """
  @spec register_service(map()) :: :ok | {:error, term()}
  def register_service(service_def) do
    id = service_def[:id] || service_def["id"]
    name = service_def[:name] || service_def["name"]

    case Fusebox.HAProxy.validate_service_def(id, name, service_def) do
      :ok -> do_register_service(service_def, id, name)
      {:error, _} = err -> err
    end
  end

  defp do_register_service(service_def, id, name) do
    domains = service_def[:domains] || service_def["domains"] || []
    tls = Map.get(service_def, :tls, Map.get(service_def, "tls", true))
    entrypoints = service_def[:entrypoints] || service_def["entrypoints"] || ["web", "websecure"]
    health_check = service_def[:health_check] || service_def["health_check"]

    # Support both multi-backend (servers list) and legacy single-backend (address + port)
    servers = service_def[:servers] || service_def["servers"]

    server_urls =
      if is_list(servers) && servers != [] do
        servers
      else
        address = service_def[:address] || service_def["address"]
        port = service_def[:port] || service_def["port"]
        ["http://#{address}:#{port}"]
      end

    Logger.info("Registering Traefik service",
      service_id: id,
      service_name: name,
      domains: inspect(domains),
      backends: length(server_urls)
    )

    start_time = System.monotonic_time(:microsecond)

    yaml = build_config(name, server_urls, domains, tls, entrypoints, health_check)
    path = config_path(id)

    with :ok <- Fusebox.FS.write_file(path, yaml) do
      duration = System.monotonic_time(:microsecond) - start_time

      :telemetry.execute(
        [:fusebox, :traefik, :register],
        %{duration: duration},
        %{service_id: id, service_name: name}
      )

      Logger.info("Traefik config written",
        service_id: id,
        path: path,
        duration_ms: div(duration, 1_000)
      )

      :ok
    end
  end

  @doc """
  Deregister a service by removing its Traefik config file.
  """
  @spec deregister_service(String.t()) :: :ok | {:error, term()}
  def deregister_service(service_id) do
    with {:ok, _} <- Fusebox.Validate.vm_name(service_id) do
      do_deregister_service(service_id)
    end
  end

  defp do_deregister_service(service_id) do
    path = config_path(service_id)

    Logger.info("Deregistering Traefik service", service_id: service_id, path: path)

    start_time = System.monotonic_time(:microsecond)

    result =
      if Fusebox.FS.exists?(path) do
        case File.rm(path) do
          :ok -> :ok
          {:error, reason} -> {:error, reason}
        end
      else
        :ok
      end

    case result do
      :ok ->
        duration = System.monotonic_time(:microsecond) - start_time

        :telemetry.execute(
          [:fusebox, :traefik, :deregister],
          %{duration: duration},
          %{service_id: service_id}
        )

        :ok

      {:error, reason} ->
        Logger.error("Failed to deregister Traefik service",
          service_id: service_id,
          reason: inspect(reason)
        )

        {:error, reason}
    end
  end

  @doc """
  List all registered service config files.
  """
  @spec list_services() :: {:ok, [String.t()]} | {:error, term()}
  def list_services do
    case Fusebox.FS.list_dir(@dynamic_dir) do
      {:ok, files} ->
        services =
          files
          |> Enum.filter(&String.ends_with?(&1, ".yml"))
          |> Enum.map(&String.trim_trailing(&1, ".yml"))

        {:ok, services}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Build Traefik dynamic config YAML for a service.
  #
  # Accepts a list of backend URLs for multi-server load balancing.
  # When multiple URLs are provided, Traefik health checks each backend
  # and only routes to healthy ones — enabling cross-server failover.
  #
  # We use explicit string building rather than a YAML library to keep
  # dependencies minimal — the structure is fixed and simple.
  defp build_config(name, server_urls, domains, tls, entrypoints, health_check) do
    host_rule = domains |> Enum.map(&"Host(`#{&1}`)") |> Enum.join(" || ")

    lines = [
      "# Managed by Fusebox — do not edit manually",
      "http:",
      "  routers:",
      "    #{name}:",
      "      rule: \"#{host_rule}\"",
      "      entryPoints:"
    ]

    lines = lines ++ Enum.map(entrypoints, &"        - #{&1}")
    lines = if tls, do: lines ++ ["      tls:", "        certResolver: letsencrypt"], else: lines
    lines = lines ++ ["      service: #{name}"]

    lines =
      lines ++
        [
          "  services:",
          "    #{name}:",
          "      loadBalancer:"
        ]

    # Sticky sessions ensure long-poll and WebSocket reconnects hit the same backend.
    # Without this, Traefik round-robins requests and LiveView sessions break because
    # the session exists on only one backend.
    lines =
      if length(server_urls) > 1 do
        lines ++
          [
            "        sticky:",
            "          cookie:",
            "            name: srv_id",
            "            httpOnly: true"
          ]
      else
        lines
      end

    lines = lines ++ ["        servers:"]
    lines = lines ++ Enum.map(server_urls, &"          - url: \"#{&1}\"")

    lines =
      if health_check do
        path = health_check[:path] || health_check["path"] || "/health"
        interval = health_check[:interval] || health_check["interval"] || "5s"
        timeout = health_check[:timeout] || health_check["timeout"] || "3s"

        lines ++
          [
            "        healthCheck:",
            "          path: #{path}",
            "          interval: #{interval}",
            "          timeout: #{timeout}"
          ]
      else
        lines
      end

    Enum.join(lines, "\n") <> "\n"
  end

  defp config_path(service_id) do
    Path.join(@dynamic_dir, "#{service_id}.yml")
  end
end
