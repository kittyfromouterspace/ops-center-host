defmodule Fusebox.Telemetry do
  @moduledoc """
  Telemetry supervisor for Fusebox.

  Runs a TelemetryPoller at 10s intervals collecting BEAM VM metrics,
  host metrics via /proc, and Fusebox-specific metrics. Attaches
  handlers for all [:fusebox, *] event prefixes.
  """
  use Supervisor

  require Logger

  def start_link(arg) do
    Supervisor.start_link(__MODULE__, arg, name: __MODULE__)
  end

  @impl true
  def init(_arg) do
    children = [
      {:telemetry_poller,
       measurements: [
         {__MODULE__, :fusebox_metrics, []}
       ],
       period: :timer.seconds(10),
       name: Fusebox.TelemetryPoller}
    ]

    :ok = attach_handlers()

    Supervisor.init(children, strategy: :one_for_one)
  end

  @doc false
  def fusebox_metrics do
    # BEAM VM metrics
    memory = :erlang.memory()

    :telemetry.execute([:fusebox, :beam, :memory], %{
      total: memory[:total],
      processes: memory[:processes],
      ets: memory[:ets],
      binary: memory[:binary],
      atom: memory[:atom]
    })

    :telemetry.execute([:fusebox, :beam, :system], %{
      process_count: :erlang.system_info(:process_count),
      run_queue: :erlang.statistics(:total_run_queue_lengths_all),
      port_count: :erlang.system_info(:port_count)
    })

    # Host CPU + memory read from /proc, NOT os_mon. The os_mon port programs
    # (cpu_sup/memsup) die under heavy host load — a saturated CPU + page-cache
    # spike during a VM rootfs copy starves the external port helper; os_mon then
    # restart-escalates past its supervisor intensity and takes the whole fusebox
    # BEAM down (the 2026-06-05 build-pipeline crash-loop: fusebox restarted 16×
    # in 30 min, blocking every swap on host1). A /proc read has no port to die
    # and is cheap — same approach already used for load_avg + disk below.
    cpu_util = read_cpu_util()
    {mem_total, mem_alloc, _} = read_memory_data()

    # B-005: include disk_free_gb and load_avg so OpsCenter can alert on
    # low disk (artifacts directory) without requiring a separate agent.
    disk_free_gb = read_disk_free_gb("/var/lib/firecracker")
    load_avg = read_load_avg()

    :telemetry.execute([:fusebox, :host, :resources], %{
      cpu_percent: cpu_util,
      memory_total: mem_total,
      memory_used: mem_alloc,
      disk_free_gb: disk_free_gb,
      load_avg: load_avg
    })

    # Fusebox-specific metrics
    vm_count =
      try do
        DynamicSupervisor.count_children(Fusebox.VM.Supervisor)[:active] || 0
      rescue
        _ -> 0
      catch
        _, _ -> 0
      end

    :telemetry.execute([:fusebox, :status], %{
      active_vms: vm_count,
      node: node()
    })
  end

  # Read free space on the filesystem containing `path`. Returns GB as a
  # float, or 0.0 on any error (df not available, path missing, etc.).
  defp read_disk_free_gb(path) do
    case System.cmd("df", ["--output=avail", "--block-size=1", path], stderr_to_stdout: true) do
      {output, 0} ->
        output
        |> String.split("\n", trim: true)
        |> Enum.drop(1)
        |> List.first("0")
        |> String.trim()
        |> Integer.parse()
        |> case do
          {bytes, _} -> Float.round(bytes / 1_073_741_824, 2)
          :error -> 0.0
        end

      _ ->
        0.0
    end
  rescue
    _ -> 0.0
  end

  # CPU utilization % from two /proc/stat samples. Caches the previous sample in
  # :persistent_term so each tick computes the delta over the tick interval.
  # Returns 0.0 on the first call or any parse failure. Replaces :cpu_sup.util/0
  # (whose external port crashes under load — see the call site).
  defp read_cpu_util do
    case read_proc_stat_cpu() do
      {:ok, {busy, total}} ->
        {prev_busy, prev_total} = :persistent_term.get({__MODULE__, :cpu_sample}, {busy, total})
        :persistent_term.put({__MODULE__, :cpu_sample}, {busy, total})
        dt = total - prev_total
        db = busy - prev_busy
        if dt > 0 and db >= 0, do: Float.round(db * 100.0 / dt, 1), else: 0.0

      :error ->
        0.0
    end
  rescue
    _ -> 0.0
  end

  defp read_proc_stat_cpu do
    with {:ok, content} <- File.read("/proc/stat"),
         line when is_binary(line) <-
           content |> String.split("\n") |> Enum.find(&String.starts_with?(&1, "cpu ")) do
      nums =
        line
        |> String.split(~r/\s+/, trim: true)
        |> Enum.drop(1)
        |> Enum.map(&String.to_integer/1)

      case nums do
        [_user, _nice, _system, idle | rest] ->
          iowait = List.first(rest) || 0
          total = Enum.sum(nums)
          {:ok, {total - (idle + iowait), total}}

        _ ->
          :error
      end
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  # {total_bytes, used_bytes, nil} from /proc/meminfo (used = total - available),
  # matching the shape fusebox consumed from :memsup.get_memory_data/0.
  defp read_memory_data do
    case File.read("/proc/meminfo") do
      {:ok, content} ->
        vals = parse_meminfo(content)
        total = Map.get(vals, "MemTotal", 0) * 1024
        avail = Map.get(vals, "MemAvailable", 0) * 1024
        {total, max(total - avail, 0), nil}

      _ ->
        {0, 0, nil}
    end
  rescue
    _ -> {0, 0, nil}
  end

  defp parse_meminfo(content) do
    content
    |> String.split("\n", trim: true)
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(~r/^(\w+):\s+(\d+)\s*kB/, line) do
        [_, k, v] -> Map.put(acc, k, String.to_integer(v))
        _ -> acc
      end
    end)
  end

  defp read_load_avg do
    case File.read("/proc/loadavg") do
      {:ok, content} ->
        content
        |> String.split(" ")
        |> List.first("0.0")
        |> Float.parse()
        |> case do
          {f, _} -> f
          :error -> 0.0
        end

      _ ->
        0.0
    end
  rescue
    _ -> 0.0
  end

  defp attach_handlers do
    events = [
      [:fusebox, :vm, :start],
      [:fusebox, :vm, :start_with_env],
      [:fusebox, :vm, :stop],
      [:fusebox, :vm, :state_change],
      [:fusebox, :vm, :wait_ready],
      [:fusebox, :vm, :crash],
      [:fusebox, :ssh, :exec],
      [:fusebox, :image, :inject],
      [:fusebox, :image, :prebake],
      [:fusebox, :fs, :operation],
      [:fusebox, :file_transfer, :pull],
      [:fusebox, :file_transfer, :send],
      [:fusebox, :build_server, :fetch],
      [:fusebox, :build_server, :exec],
      [:fusebox, :health, :check],
      [:fusebox, :systemd, :action],
      [:fusebox, :cleanup, :run],
      [:fusebox, :lock, :acquire],
      [:fusebox, :lock, :timeout],
      [:fusebox, :scheduler, :deploy],
      [:fusebox, :scheduler, :place_one],
      [:fusebox, :scheduler, :insufficient_capacity],
      [:fusebox, :pool, :claim],
      [:fusebox, :pool, :replenish],
      [:fusebox, :pool, :stale_cleanup],
      # B-005: control-plane level events (monitoring proposal §10.1)
      [:fusebox, :deploy, :step],
      [:fusebox, :rpc, :call]
    ]

    :telemetry.attach_many(
      "fusebox-telemetry-handler",
      events,
      &__MODULE__.handle_event/4,
      nil
    )
  end

  @doc false
  def handle_event(event, measurements, metadata, _config) do
    event_name = Enum.join(event, ".")

    Logger.debug("Telemetry: #{event_name}",
      event: event_name,
      measurements: inspect(measurements),
      metadata: inspect(metadata)
    )
  end
end
