defmodule Fusebox.CgroupReader do
  @moduledoc """
  Host-side cgroup v2 resource metrics for the Firecracker VMs (B-117).

  Each VM runs as a `fusebox-vm-<name>.service` transient unit under
  `firecracker.slice` (`Fusebox.SystemdRun`), so the kernel charges its CPU,
  memory, and IO to
  `/sys/fs/cgroup/firecracker.slice/fusebox-vm-<name>.service/`. This is the
  **scheduler-facing** source of truth for VM consumption — it includes the
  actual Firecracker process charge as the host sees it — and replaces the
  guest-self-reported memory/CPU in the in-VM heartbeat (ops_center_runtime keeps
  only guest-only facts: cluster peers, migrations, app health, guest rootfs
  fullness).

  Pure I/O, never shells out (`File.read/1` of cgroup v2 files). Every field is
  best-effort: a missing/unreadable file **omits** that field rather than
  reporting a misleading zero. CPU is reported as the cumulative
  `usage_usec`; percent is derived downstream (OpsCenter) from deltas between
  heartbeats.

  ## Page-cache caveat

  `memory.current` includes reclaimable file-backed page cache. For leak
  diagnosis the truer "in use" figure is `memory.stat anon`; `file` is cache.
  Both are emitted (`cgroup_mem_anon_mb` / `cgroup_mem_file_mb`) so alert text
  and runbooks can distinguish them (manifest/B-117 note).
  """

  @cgroup_root "/sys/fs/cgroup"
  @slice "firecracker.slice"
  @unit_prefix "fusebox-vm-"
  @unit_suffix ".service"

  @mb 1_048_576

  @doc """
  Read the cgroup v2 metrics for a VM by name. Returns a map with any of:

    * `:cgroup_mem_used_mb`   — `memory.current` (incl. page cache)
    * `:cgroup_mem_limit_mb`  — `memory.max` (omitted when `max`/unlimited)
    * `:cgroup_mem_peak_mb`   — `memory.peak`
    * `:cgroup_mem_anon_mb`   — `memory.stat anon` (true RSS)
    * `:cgroup_mem_file_mb`   — `memory.stat file` (reclaimable cache)
    * `:cgroup_cpu_usage_usec`— `cpu.stat usage_usec` (cumulative)
    * `:cgroup_io_read_bytes` / `:cgroup_io_write_bytes` — summed across devices

  Unreadable files are omitted. `root` is injectable for tests.
  """
  @spec read_for_vm(String.t(), Path.t()) :: %{optional(atom()) => integer()}
  def read_for_vm(name, root \\ @cgroup_root) do
    base = Path.join([root, @slice, "#{@unit_prefix}#{name}#{@unit_suffix}"])
    mem_stat = read_file(base, "memory.stat")

    %{}
    |> maybe_put(:cgroup_mem_used_mb, bytes_to_mb(read_int(base, "memory.current")))
    |> maybe_put(:cgroup_mem_limit_mb, bytes_to_mb(parse_mem_max(read_file(base, "memory.max"))))
    |> maybe_put(:cgroup_mem_peak_mb, bytes_to_mb(read_int(base, "memory.peak")))
    |> maybe_put(:cgroup_mem_anon_mb, bytes_to_mb(parse_kv(mem_stat, "anon")))
    |> maybe_put(:cgroup_mem_file_mb, bytes_to_mb(parse_kv(mem_stat, "file")))
    |> maybe_put(:cgroup_cpu_usage_usec, parse_kv(read_file(base, "cpu.stat"), "usage_usec"))
    |> merge_io(parse_io_stat(read_file(base, "io.stat")))
    # B-117 Phase 2.5: PSI pressure (the "is this resource a bottleneck" signal,
    # immune to the anon/cache confusion — a cache-warm VM shows ~0) + cumulative
    # OOM kills. `some avg10` = % of the last 10s at least one task stalled on the
    # resource. Same cheap File.read; PSI accounting is already on kernel-wide.
    |> maybe_put(:psi_cpu_some_avg10, parse_psi(read_file(base, "cpu.pressure"), "some"))
    |> maybe_put(:psi_mem_some_avg10, parse_psi(read_file(base, "memory.pressure"), "some"))
    |> maybe_put(:psi_io_some_avg10, parse_psi(read_file(base, "io.pressure"), "some"))
    |> maybe_put(:cgroup_oom_kill, parse_kv(read_file(base, "memory.events"), "oom_kill"))
  end

  # ── Pure parsers (unit-tested) ────────────────────────────────────────

  @doc "Find an integer value for `key` in a space-separated `key value` file (memory.stat, cpu.stat)."
  @spec parse_kv(String.t() | nil, String.t()) :: integer() | nil
  def parse_kv(nil, _key), do: nil

  def parse_kv(content, key) do
    content
    |> String.split("\n", trim: true)
    |> Enum.find_value(fn line ->
      case String.split(line, " ", trim: true) do
        [^key, val] -> parse_int(val)
        _ -> nil
      end
    end)
  end

  @doc """
  Extract `avg10` from a PSI `.pressure` file line of the given kind
  (`"some"` | `"full"`). A `.pressure` file looks like:

      some avg10=0.00 avg60=0.00 avg300=0.00 total=4373468
      full avg10=0.00 avg60=0.00 avg300=0.00 total=4372322

  Returns the float (0..100, % of the last 10s stalled), or nil if the file or
  line is absent (e.g. cpu.pressure has no `full` on some kernels).
  """
  @spec parse_psi(String.t() | nil, String.t()) :: float() | nil
  def parse_psi(nil, _kind), do: nil

  def parse_psi(content, kind) do
    content
    |> String.split("\n", trim: true)
    |> Enum.find_value(fn line ->
      case String.split(line, " ", trim: true) do
        [^kind | fields] -> psi_avg10(fields)
        _ -> nil
      end
    end)
  end

  defp psi_avg10(fields) do
    Enum.find_value(fields, fn f ->
      case String.split(f, "=", parts: 2) do
        ["avg10", v] -> parse_float(v)
        _ -> nil
      end
    end)
  end

  defp parse_float(str) when is_binary(str) do
    case Float.parse(str) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_float(_), do: nil

  @doc "memory.max is either a byte count or the literal `max` (no limit → nil)."
  @spec parse_mem_max(String.t() | nil) :: integer() | nil
  def parse_mem_max(nil), do: nil

  def parse_mem_max(content) do
    case String.trim(content) do
      "max" -> nil
      other -> parse_int(other)
    end
  end

  @doc """
  io.stat is one line per device: `MAJ:MIN rbytes=N wbytes=N rios=N ...`.
  Sum `rbytes`/`wbytes` across devices. Empty content → `%{}` (omit).
  """
  @spec parse_io_stat(String.t() | nil) :: %{optional(atom()) => integer()}
  def parse_io_stat(nil), do: %{}

  def parse_io_stat(content) do
    lines = String.split(content, "\n", trim: true)

    {r, w, seen?} =
      Enum.reduce(lines, {0, 0, false}, fn line, {r, w, seen?} ->
        fields = io_fields(line)
        rb = Map.get(fields, "rbytes")
        wb = Map.get(fields, "wbytes")

        if is_nil(rb) and is_nil(wb) do
          {r, w, seen?}
        else
          {r + (rb || 0), w + (wb || 0), true}
        end
      end)

    if seen?, do: %{cgroup_io_read_bytes: r, cgroup_io_write_bytes: w}, else: %{}
  end

  defp io_fields(line) do
    line
    |> String.split(" ", trim: true)
    |> Enum.reduce(%{}, fn token, acc ->
      case String.split(token, "=", parts: 2) do
        [k, v] -> Map.put(acc, k, parse_int(v))
        _ -> acc
      end
    end)
  end

  # ── File helpers ──────────────────────────────────────────────────────

  defp read_file(base, file) do
    case File.read(Path.join(base, file)) do
      {:ok, content} -> content
      _ -> nil
    end
  end

  defp read_int(base, file) do
    case read_file(base, file) do
      nil -> nil
      content -> parse_int(String.trim(content))
    end
  end

  defp parse_int(nil), do: nil

  defp parse_int(str) when is_binary(str) do
    case Integer.parse(str) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp parse_int(_), do: nil

  defp bytes_to_mb(nil), do: nil
  defp bytes_to_mb(bytes) when is_integer(bytes), do: div(bytes, @mb)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp merge_io(map, io) when map_size(io) == 0, do: map
  defp merge_io(map, io), do: Map.merge(map, io)
end
