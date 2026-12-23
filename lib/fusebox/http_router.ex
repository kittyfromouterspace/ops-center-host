defmodule Fusebox.HttpRouter do
  @moduledoc """
  Minimal Bandit Plug router on the fc-bridge gateway.

  Surface and who may call it (B-1460):

    * `POST /ready/:name` — VM init readiness signal. The caller's source IP must
      be the fc-bridge IP of that exact VM.
    * `POST /api/v1/vms/:name/ready` — legacy fc-hostd URL, same instance check.
    * `POST /app-ready/:name` — application readiness, same instance check.
    * `GET /logs/:name/stream` — serial-log SSE. Host sources only; guests have
      no legitimate need to read another VM's serial console.
    * `POST /falco/events` — host security events. Host sources only; Falco runs
      on the host and never needs to cross the guest bridge.
    * `GET /ping` — health check. Host sources only: it names the node, and no
      guest uses it.
    * `GET /metrics` — Prometheus exposition of host-level BEAM metrics plus the
      VM count. Host sources only: host internals are no guest's business.

  Binding to the fc-bridge gateway isolates the listener from the public
  Internet, but not from mutually untrusted guests. Every mutating or
  data-bearing route above therefore authenticates its caller: readiness is
  bound to the VM's own IP, and the host-only routes reject any source that is
  not one of this host's own addresses. Unknown paths answer 404.

  The instance lookup goes through `vm_ip/1`, which tests can replace with
  `Application.put_env(:fusebox, :http_vm_ip_resolver, fun)`.
  """
  use Plug.Router

  import Bitwise

  plug(:match)
  plug(:authenticate)
  plug(:dispatch)

  # B-1460: authenticate before dispatch. A wrong-VM readiness signal, a guest
  # reading another VM's serial log, or a guest injecting Falco events must all
  # fail before any handler runs.
  def authenticate(conn, _opts) do
    case auth_requirement(conn) do
      :open ->
        conn

      :host ->
        if host_source?(conn), do: conn, else: forbidden(conn)

      {:vm, name} ->
        if vm_source?(conn, name), do: conn, else: forbidden(conn)
    end
  end

  defp auth_requirement(%Plug.Conn{method: "POST", path_info: ["ready", name]}),
    do: {:vm, name}

  defp auth_requirement(%Plug.Conn{
         method: "POST",
         path_info: ["api", "v1", "vms", name, "ready"]
       }),
       do: {:vm, name}

  defp auth_requirement(%Plug.Conn{method: "POST", path_info: ["app-ready", name]}),
    do: {:vm, name}

  defp auth_requirement(%Plug.Conn{method: "GET", path_info: ["logs", _name, "stream"]}),
    do: :host

  defp auth_requirement(%Plug.Conn{method: "POST", path_info: ["falco", "events"]}),
    do: :host

  defp auth_requirement(%Plug.Conn{method: "GET", path_info: ["ping"]}), do: :host
  defp auth_requirement(%Plug.Conn{method: "GET", path_info: ["metrics"]}), do: :host

  defp auth_requirement(_conn), do: :open

  defp forbidden(conn) do
    conn
    |> send_resp(403, Jason.encode!(%{error: "forbidden"}))
    |> halt()
  end

  # A VM may signal only for itself. `Fusebox.VM.ip/1` is host-owned state: the
  # fc-bridge address allocated at boot, which a guest cannot impersonate.
  defp vm_source?(conn, name) do
    case vm_ip(name) do
      {:ok, ip} when is_binary(ip) ->
        case :inet.parse_address(String.to_charlist(ip)) do
          {:ok, expected} -> normalize_ip(expected) == normalize_ip(conn.remote_ip)
          {:error, _} -> false
        end

      _ ->
        false
    end
  end

  defp vm_ip(name) do
    case Application.get_env(:fusebox, :http_vm_ip_resolver) do
      fun when is_function(fun, 1) -> fun.(name)
      _ -> Fusebox.VM.ip(name)
    end
  end

  # Falco and the serial-log consumer run on the host. Accept only addresses
  # belonging to this host (loopback plus the fc-bridge gateway / WG IPs).
  defp host_source?(conn) do
    remote = normalize_ip(conn.remote_ip)

    case :inet.getifaddrs() do
      {:ok, ifaddrs} ->
        ifaddrs
        |> Enum.flat_map(fn {_iface, opts} -> Keyword.get_values(opts, :addr) end)
        |> Enum.map(&normalize_ip/1)
        |> Enum.member?(remote)

      {:error, _} ->
        false
    end
  end

  # Bandit may hand us an IPv4-mapped IPv6 tuple; collapse it so a VM's v4
  # fc-bridge address matches whether the socket reports v4 or mapped v6.
  defp normalize_ip({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: {hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF}

  defp normalize_ip(ip), do: ip

  post "/ready/:name" do
    Fusebox.ReadinessServer.signal_ready(name)
    send_resp(conn, 200, Jason.encode!(%{status: "ok", name: name}))
  end

  # Compat route for rootfs init scripts that use the old fc-hostd URL format
  post "/api/v1/vms/:name/ready" do
    Fusebox.ReadinessServer.signal_ready(name)
    send_resp(conn, 200, Jason.encode!(%{status: "ok", name: name}))
  end

  post "/app-ready/:name" do
    Fusebox.ReadinessServer.signal_app_ready(name)
    send_resp(conn, 200, Jason.encode!(%{status: "ok", name: name}))
  end

  post "/falco/events" do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 1_048_576)

    events =
      case Jason.decode(body) do
        {:ok, %{"rule" => _} = single} -> [single]
        {:ok, list} when is_list(list) -> list
        _ -> []
      end

    for event_payload <- events do
      event = Fusebox.Security.Event.from_falco(event_payload)
      Fusebox.Security.EventBuffer.ingest(event)
    end

    send_resp(conn, 200, Jason.encode!(%{status: "ok", ingested: length(events)}))
  end

  get "/ping" do
    send_resp(conn, 200, Jason.encode!(%{status: "ok", node: to_string(node())}))
  end

  get "/metrics" do
    metrics = collect_prometheus_metrics()
    send_resp(conn, 200, metrics)
  end

  get "/logs/:name/stream" do
    conn =
      conn
      |> put_resp_header("content-type", "text/event-stream")
      |> put_resp_header("cache-control", "no-cache")
      |> put_resp_header("connection", "keep-alive")
      |> send_chunked(200)

    case Fusebox.VM.stream_logs(name, caller: self(), backlog: 50) do
      {:ok, _pid} ->
        stream_loop(conn, name)

      {:error, reason} ->
        {:ok, conn} = chunk(conn, "event: error\ndata: #{inspect(reason)}\n\n")
        conn
    end
  end

  match _ do
    send_resp(conn, 404, Jason.encode!(%{error: "not_found"}))
  end

  defp stream_loop(conn, name) do
    receive do
      {:vm_log, ^name, line} ->
        case chunk(conn, "event: log\ndata: #{line}\n\n") do
          {:ok, conn} -> stream_loop(conn, name)
          {:error, _} -> Fusebox.VM.LogStreamer.remove_subscriber(name, self())
        end
    after
      30_000 ->
        # Send keepalive
        case chunk(conn, ": keepalive\n\n") do
          {:ok, conn} -> stream_loop(conn, name)
          {:error, _} -> Fusebox.VM.LogStreamer.remove_subscriber(name, self())
        end
    end
  end

  defp collect_prometheus_metrics do
    memory = :erlang.memory()
    process_count = :erlang.system_info(:process_count)
    run_queue = :erlang.statistics(:total_run_queue_lengths_all)

    vm_count =
      try do
        DynamicSupervisor.count_children(Fusebox.VM.Supervisor)[:active] || 0
      rescue
        _ -> 0
      catch
        _, _ -> 0
      end

    """
    # HELP fusebox_beam_memory_bytes BEAM memory usage in bytes
    # TYPE fusebox_beam_memory_bytes gauge
    fusebox_beam_memory_bytes{type="total"} #{memory[:total]}
    fusebox_beam_memory_bytes{type="processes"} #{memory[:processes]}
    fusebox_beam_memory_bytes{type="ets"} #{memory[:ets]}
    fusebox_beam_memory_bytes{type="binary"} #{memory[:binary]}
    # HELP fusebox_beam_process_count Number of BEAM processes
    # TYPE fusebox_beam_process_count gauge
    fusebox_beam_process_count #{process_count}
    # HELP fusebox_beam_run_queue_length Total run queue length
    # TYPE fusebox_beam_run_queue_length gauge
    fusebox_beam_run_queue_length #{run_queue}
    # HELP fusebox_active_vms Number of active VMs on this host
    # TYPE fusebox_active_vms gauge
    fusebox_active_vms #{vm_count}
    # HELP fusebox_info Fusebox node info
    # TYPE fusebox_info gauge
    fusebox_info{node="#{node()}",version="#{Fusebox.version()}"} 1
    """
  end
end
