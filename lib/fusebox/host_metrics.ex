defmodule Fusebox.HostMetrics do
  @moduledoc """
  Host-level CPU / memory / disk for the bare-metal host (B-170 fold of
  fleet-rebuild-2026).

  Fusebox is the single writer of host-charged facts (manifest §1.4) — it
  already reports per-VM cgroup consumption (B-117) and, post-B-190, per-VM
  disk from the instance zvols. This module adds the *host's own* CPU / memory /
  disk so OpsCenter can retire the node_exporter → vmagent → VictoriaMetrics
  pipeline entirely (the `MetricsCollector` Oban job): the values ride the
  existing bare-metal heartbeat (`HeartbeatPump.post_self_bare_metal`) and the
  OpsCenter heartbeat controller persists them as the per-server `Metric` rows
  `DiskHigh` + the dashboards already read.

  All pure I/O, best-effort: a missing/unreadable source **omits** that field
  rather than reporting a misleading zero. CPU needs two samples to produce a
  rate, so the very first tick after boot omits `host_cpu_pct`.

  Sources:

    * `host_cpu_pct`  — `/proc/stat` busy/total delta between ticks (prior
      snapshot stashed in `:persistent_term`; the pump is the only caller and
      ticks on a fixed cadence, so the delta window is the heartbeat interval).
    * `host_mem_pct`  — `/proc/meminfo` `1 - MemAvailable/MemTotal`.
    * `host_disk_pct` — `zpool list -Hp -o capacity`, the **max** capacity across
      all pools (the worst pool is the "host disk high" signal — the firecracker
      store, the cold pool, whichever fills first all threaten the platform).
  """

  require Logger

  @cpu_key {__MODULE__, :prev_cpu}

  @doc """
  Collect host CPU/mem/disk as a heartbeat-ready map. Omits any field whose
  source is unavailable; never raises.
  """
  @spec collect() :: %{optional(atom()) => number()}
  def collect do
    %{}
    |> maybe_put(:host_cpu_pct, host_cpu_pct())
    |> maybe_put(:host_mem_pct, host_mem_pct())
    |> maybe_put(:host_disk_pct, host_disk_pct())
    # B-591: swap saturation + load average — the 2026-07-14 sweep found swap
    # pinned ~99% on both serving hosts, invisible to every MCP tool.
    |> maybe_put(:host_swap_pct, host_swap_pct())
    |> Map.merge(host_load())
  rescue
    e ->
      Logger.warning("HostMetrics.collect crashed: #{inspect(e)}")
      %{}
  catch
    kind, reason ->
      Logger.warning("HostMetrics.collect threw: #{kind} #{inspect(reason)}")
      %{}
  end

  # ── CPU ───────────────────────────────────────────────────────────────

  @doc false
  @spec host_cpu_pct() :: float() | nil
  def host_cpu_pct do
    with {:ok, content} <- File.read("/proc/stat"),
         {busy, total} when total > 0 <- parse_proc_stat_cpu(content) do
      prev = :persistent_term.get(@cpu_key, nil)
      :persistent_term.put(@cpu_key, {busy, total})
      cpu_pct_from_deltas(prev, {busy, total})
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Parse the aggregate `cpu` line of `/proc/stat` into `{busy, total}` jiffies.

  Line: `cpu user nice system idle iowait irq softirq steal guest guest_nice`.
  `idle` counts `idle + iowait`; `busy` is everything else; `total` is the sum.
  Returns `:error` if the line is absent or malformed.
  """
  @spec parse_proc_stat_cpu(String.t()) :: {non_neg_integer(), non_neg_integer()} | :error
  def parse_proc_stat_cpu(content) when is_binary(content) do
    content
    |> String.split("\n", trim: true)
    |> Enum.find(&String.starts_with?(&1, "cpu "))
    |> case do
      nil ->
        :error

      line ->
        fields =
          line
          |> String.trim_leading("cpu")
          |> String.split(" ", trim: true)
          |> Enum.map(&Integer.parse/1)

        if Enum.any?(fields, &(&1 == :error)) or fields == [] do
          :error
        else
          nums = Enum.map(fields, fn {n, _} -> n end)
          total = Enum.sum(nums)
          # idle = field 4 (idle) + field 5 (iowait), both 1-indexed in the spec
          idle = Enum.at(nums, 3, 0) + Enum.at(nums, 4, 0)
          {total - idle, total}
        end
    end
  end

  @doc """
  CPU % busy from a prior and current `{busy, total}` sample. `nil`/zero-delta
  prior (first tick, or no scheduler movement) → `nil` (omit rather than lie).
  """
  @spec cpu_pct_from_deltas(
          {non_neg_integer(), non_neg_integer()} | nil,
          {non_neg_integer(), non_neg_integer()}
        ) :: float() | nil
  def cpu_pct_from_deltas(nil, _now), do: nil

  def cpu_pct_from_deltas({prev_busy, prev_total}, {busy, total}) do
    d_total = total - prev_total
    d_busy = busy - prev_busy

    if d_total > 0 and d_busy >= 0 do
      Float.round(d_busy / d_total * 100, 1)
    else
      nil
    end
  end

  # ── Memory ────────────────────────────────────────────────────────────

  @doc false
  @spec host_mem_pct() :: float() | nil
  def host_mem_pct do
    case File.read("/proc/meminfo") do
      {:ok, content} -> parse_meminfo_pct(content)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  `/proc/meminfo` → used % = `(MemTotal - MemAvailable) / MemTotal * 100`.
  `MemAvailable` (not `MemFree`) is the kernel's own reclaim-aware estimate.
  """
  @spec parse_meminfo_pct(String.t()) :: float() | nil
  def parse_meminfo_pct(content) when is_binary(content) do
    values =
      content
      |> String.split("\n", trim: true)
      |> Enum.reduce(%{}, fn
        "MemTotal:" <> rest, acc -> put_kb(acc, :total, rest)
        "MemAvailable:" <> rest, acc -> put_kb(acc, :avail, rest)
        _line, acc -> acc
      end)

    case values do
      %{total: total, avail: avail} when total > 0 and avail >= 0 ->
        Float.round((total - avail) / total * 100, 1)

      _ ->
        nil
    end
  end

  # ── Swap ──────────────────────────────────────────────────────────────

  @doc false
  @spec host_swap_pct() :: float() | nil
  def host_swap_pct do
    case File.read("/proc/meminfo") do
      {:ok, content} -> parse_swap_pct(content)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  `/proc/meminfo` → swap used % = `(SwapTotal - SwapFree) / SwapTotal * 100`.
  `nil` when there is no swap (`SwapTotal == 0`) — omit rather than divide by
  zero or report a misleading 0%.
  """
  @spec parse_swap_pct(String.t()) :: float() | nil
  def parse_swap_pct(content) when is_binary(content) do
    values =
      content
      |> String.split("\n", trim: true)
      |> Enum.reduce(%{}, fn
        "SwapTotal:" <> rest, acc -> put_kb(acc, :total, rest)
        "SwapFree:" <> rest, acc -> put_kb(acc, :free, rest)
        _line, acc -> acc
      end)

    case values do
      %{total: total, free: free} when total > 0 and free >= 0 ->
        Float.round((total - free) / total * 100, 1)

      _ ->
        nil
    end
  end

  # ── Load average ──────────────────────────────────────────────────────

  @doc false
  @spec host_load() :: %{optional(atom()) => float()}
  def host_load do
    case File.read("/proc/loadavg") do
      {:ok, content} -> parse_loadavg(content)
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  @doc """
  Parse `/proc/loadavg` (`0.87 1.25 1.35 1/1234 5678`) into
  `%{host_load1:, host_load5:, host_load15:}`. Returns `%{}` (omit) if the
  three leading floats can't be read.
  """
  @spec parse_loadavg(String.t()) :: %{optional(atom()) => float()}
  def parse_loadavg(content) when is_binary(content) do
    case content |> String.split(~r/\s+/, trim: true) do
      [l1, l5, l15 | _] ->
        with {f1, _} <- Float.parse(l1),
             {f5, _} <- Float.parse(l5),
             {f15, _} <- Float.parse(l15) do
          %{host_load1: f1, host_load5: f5, host_load15: f15}
        else
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  # ── Disk (ZFS pools) ────────────────────────────────────────────────────

  @doc false
  @spec host_disk_pct() :: integer() | nil
  def host_disk_pct do
    case System.cmd("zpool", ["list", "-Hp", "-o", "capacity"], stderr_to_stdout: true) do
      {out, 0} ->
        case parse_zpool_capacity(out) do
          nil -> df_root_pct()
          pct -> pct
        end

      _ ->
        # Non-ZFS host (the not-yet-decommissioned md2 host1/2): `zpool` is
        # absent/empty. Fall back to `df` of the firecracker store so those boxes
        # still report host disk on the heartbeat — without this, retiring the
        # node_exporter pipeline (B-170) would blind `DiskHigh` on a serving host.
        df_root_pct()
    end
  rescue
    _ -> nil
  end

  # `df` percentage of the firecracker store mount (the platform-critical fs).
  defp df_root_pct do
    case System.cmd("df", ["--output=pcent", Fusebox.Config.firecracker_root()],
           stderr_to_stdout: true
         ) do
      {out, 0} -> parse_df_pcent(out)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc """
  Parse `zpool list -Hp -o capacity` (one integer percentage per pool, no `%`)
  into the **max** capacity across pools. `nil` if no parseable line.
  """
  @spec parse_zpool_capacity(String.t()) :: integer() | nil
  def parse_zpool_capacity(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.flat_map(fn line ->
      case Integer.parse(String.trim(line)) do
        {n, _} -> [n]
        :error -> []
      end
    end)
    |> case do
      [] -> nil
      caps -> Enum.max(caps)
    end
  end

  @doc """
  Parse `df --output=pcent <path>` — a header line then `  NN%`. Returns the
  integer percentage, or `nil` if unparseable.
  """
  @spec parse_df_pcent(String.t()) :: integer() | nil
  def parse_df_pcent(output) when is_binary(output) do
    output
    |> String.split("\n", trim: true)
    |> List.last()
    |> case do
      nil ->
        nil

      line ->
        case line |> String.trim() |> String.trim_trailing("%") |> Integer.parse() do
          {n, _} -> n
          :error -> nil
        end
    end
  end

  # ── helpers ──────────────────────────────────────────────────────────────

  defp put_kb(acc, key, rest) do
    case rest |> String.trim_leading() |> Integer.parse() do
      {value, _unit} -> Map.put(acc, key, value)
      :error -> acc
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
