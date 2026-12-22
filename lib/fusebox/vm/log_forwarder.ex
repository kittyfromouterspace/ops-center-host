defmodule Fusebox.VM.LogForwarder do
  @moduledoc """
  Tails VM serial console logs; optionally forwards them to VictoriaLogs.

  Subscribes to VM lifecycle events and tails each running VM's serial.log.
  B-5179: the console is tenant-controlled and bypasses the app's own log
  redaction, so lines leave the host only when
  `config :fusebox, :forward_serial_logs` is true; they are then stripped of
  ANSI codes and redacted (`Fusebox.Redact.redact_line/1`, best effort) and
  shipped via the LogShipper. Lines are tagged
  with `service: <project_slug>` so they appear under the correct project in
  OpsCenter's Signal Intel view.

  Extracts project slugs from VM names (e.g., "my-app-v1712800000" → "my_app").

  Reads are capped per poll and the file is truncated past
  `config :fusebox, :serial_log_max_bytes` (default 64 MiB), so a guest cannot
  exhaust host memory or disk through its console.
  Detects log levels from common Elixir/Erlang patterns in the output.
  """
  use GenServer

  require Logger

  @poll_interval 1_000
  # Per-poll read cap and on-disk cap for a guest's serial.log (the guest
  # controls its content and volume).
  @max_read_bytes 256 * 1024
  @max_file_bytes 64 * 1024 * 1024

  defstruct [:timer_ref, vms: %{}]

  # Per-VM tracking state
  defmodule VMState do
    @moduledoc false
    defstruct [:name, :slug, :log_path, :file_size]
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    # Subscribe to all VM lifecycle events
    Fusebox.VM.subscribe_all()

    # Pick up any already-running VMs
    state = %__MODULE__{}
    state = adopt_running_vms(state)

    timer_ref = schedule_poll()
    {:ok, %{state | timer_ref: timer_ref}}
  end

  @impl true
  def handle_info({:vm_event, name, :state_changed, %{to: vm_state}}, state)
      when vm_state in [:running, :app_ready] do
    {:noreply, track_vm(state, name)}
  end

  def handle_info({:vm_event, name, :app_ready, _payload}, state) do
    {:noreply, track_vm(state, name)}
  end

  def handle_info({:vm_event, name, event, _payload}, state)
      when event in [:stopped, :crashed] do
    {:noreply, untrack_vm(state, name)}
  end

  def handle_info(:poll, state) do
    new_state = poll_all_vms(state)
    timer_ref = schedule_poll()
    {:noreply, %{new_state | timer_ref: timer_ref}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
    :ok
  end

  # Private

  defp adopt_running_vms(state) do
    case Fusebox.VM.list() do
      {:ok, vms} ->
        Enum.reduce(vms, state, fn vm, acc ->
          if vm.state in [:running, :app_ready] do
            track_vm(acc, vm.name)
          else
            acc
          end
        end)

      _ ->
        state
    end
  end

  defp track_vm(state, name) do
    if Map.has_key?(state.vms, name) do
      state
    else
      log_path = Path.join([Fusebox.Config.instance_dir(), name, "serial.log"])

      # Start from current end of file (don't replay old logs)
      file_size =
        case File.stat(log_path) do
          {:ok, %{size: size}} -> size
          _ -> 0
        end

      slug = vm_name_to_slug(name)

      vm_state = %VMState{
        name: name,
        slug: slug,
        log_path: log_path,
        file_size: file_size
      }

      Logger.info("Log forwarding started", vm: name, service: slug)
      %{state | vms: Map.put(state.vms, name, vm_state)}
    end
  end

  defp untrack_vm(state, name) do
    if Map.has_key?(state.vms, name) do
      Logger.info("Log forwarding stopped", vm: name)
      %{state | vms: Map.delete(state.vms, name)}
    else
      state
    end
  end

  defp poll_all_vms(state) do
    new_vms =
      Map.new(state.vms, fn {name, vm_state} ->
        {name, read_and_ship(vm_state)}
      end)

    %{state | vms: new_vms}
  end

  defp read_and_ship(vm_state) do
    {entries, new_state} =
      poll_vm(vm_state,
        forward: forward_vm?(vm_state),
        max_read_bytes: @max_read_bytes,
        max_file_bytes: Application.get_env(:fusebox, :serial_log_max_bytes, @max_file_bytes)
      )

    Enum.each(entries, &Fusebox.VictoriaLogs.LogShipper.push/1)
    new_state
  end

  @doc """
  B-5179: whether guest console lines leave the host
  (`config :fusebox, :forward_serial_logs`, default false).
  """
  def forward?, do: Application.get_env(:fusebox, :forward_serial_logs, false) == true

  @marker "console_forwarding"

  @doc """
  Per VM: the control plane decides (deploy option `:console_logs`, from the
  project's stack profile or its config) and VM.Instance records it at start
  as a marker file in the instance dir, so it survives a fusebox restart and
  VM adoption. `true` writes the marker; anything else removes it.
  """
  def set_console_forwarding(instance_dir, true) do
    File.write(Path.join(instance_dir, @marker), "")
  end

  def set_console_forwarding(instance_dir, _off) do
    case File.rm(Path.join(instance_dir, @marker)) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      err -> err
    end
  end

  @doc "Whether the VM whose instance dir this is forwards its console."
  def console_forwarding?(instance_dir), do: File.exists?(Path.join(instance_dir, @marker))

  @doc false
  def forward_vm?(%VMState{log_path: log_path}),
    do: forward?() or console_forwarding?(Path.dirname(log_path))

  @doc false
  # One poll of one VM: the log entries to ship and the new tracking state.
  # The file is read (and truncated past the cap) whether or not lines are
  # forwarded; forwarded lines are stripped and redacted first (B-5179).
  def poll_vm(vm_state, opts) do
    {lines, new_state} = read_new_lines(vm_state, opts)

    entries =
      if Keyword.get(opts, :forward, false) do
        lines
        |> Enum.map(&Fusebox.Redact.redact_line/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.map(&log_entry(vm_state, &1))
      else
        []
      end

    {entries, new_state}
  end

  @doc false
  # The new lines since the last poll, bounded:
  #   * at most `:max_read_bytes` per poll — the guest controls this file, so an
  #     unbounded read is a host memory DoS; the skipped part becomes one
  #     "dropped" marker line;
  #   * the file is truncated once it exceeds `:max_file_bytes` (disk DoS);
  #   * a file that shrank (truncated) is read from the start; NUL padding left
  #     by a non-append writer after truncation is stripped.
  def read_new_lines(vm_state, opts) do
    max_read = Keyword.fetch!(opts, :max_read_bytes)
    max_file = Keyword.fetch!(opts, :max_file_bytes)

    case File.stat(vm_state.log_path) do
      {:ok, %{size: size}} ->
        pos = if size < vm_state.file_size, do: 0, else: vm_state.file_size
        {lines, pos} = read_window(vm_state.log_path, pos, size, max_read)
        {lines, maybe_truncate(vm_state, pos, size, max_file)}

      {:error, _} ->
        {[], vm_state}
    end
  end

  defp read_window(_path, pos, size, _max_read) when size <= pos, do: {[], pos}

  defp read_window(path, pos, size, max_read) do
    {start, dropped} =
      if size - pos > max_read, do: {size - max_read, size - max_read - pos}, else: {pos, 0}

    case File.open(path, [:read, :binary]) do
      {:ok, device} ->
        {:ok, _} = :file.position(device, start)
        content = IO.binread(device, size - start)
        File.close(device)

        lines =
          if is_binary(content) do
            content
            |> String.replace(<<0>>, "")
            |> String.split("\n", trim: true)
            |> then(fn ls -> if dropped > 0, do: Enum.drop(ls, 1), else: ls end)
          else
            []
          end

        marker =
          if dropped > 0,
            do: ["[fusebox] serial log: dropped #{dropped} bytes (read cap #{max_read})"],
            else: []

        {marker ++ lines, size}

      {:error, _} ->
        {[], pos}
    end
  end

  defp maybe_truncate(vm_state, pos, size, max_file) when size > max_file do
    case File.open(vm_state.log_path, [:read, :write, :binary]) do
      {:ok, device} ->
        {:ok, _} = :file.position(device, 0)
        :ok = :file.truncate(device)
        File.close(device)
        %{vm_state | file_size: 0}

      {:error, _} ->
        %{vm_state | file_size: pos}
    end
  end

  defp maybe_truncate(vm_state, pos, _size, _max_file), do: %{vm_state | file_size: pos}

  defp log_entry(vm_state, line) do
    %{
      "_msg" => line,
      "_time" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "level" => detect_level(line),
      "service" => vm_state.slug,
      "host" => to_string(node()),
      "vm" => vm_state.name,
      "source" => "serial"
    }
    |> put_artifact_hash(vm_state.name)
  end

  # B-313: stamp the deploy correlation key. The VM name is `<slug>-<12hex hash>`
  # (content-addressed), so the artifact hash is the suffix — adding it as a field
  # lets `artifact_hash:<hash>` collate every fusebox/serial/migrate line for one
  # deploy. Omitted when the name carries no hash suffix (e.g. legacy `-vN`).
  @doc false
  def put_artifact_hash(entry, name) do
    case Regex.run(~r/-([0-9a-f]{12})$/, name) do
      [_, hash] -> Map.put(entry, "artifact_hash", hash)
      _ -> entry
    end
  end

  defp detect_level(line) do
    cond do
      line =~ ~r/\[error\]/i or line =~ ~r/\*\* \(/ -> "error"
      line =~ ~r/\[warning\]/i or line =~ ~r/\[warn\]/i -> "warning"
      line =~ ~r/\[debug\]/i -> "debug"
      line =~ ~r/\[notice\]/i -> "notice"
      line =~ ~r/panic|oops|kernel bug/i -> "error"
      true -> "info"
    end
  end

  @doc false
  # The project slug for the `service` tag. VM names are `<slug>-<12 hex
  # artifact hash>` (B-313) or legacy `<slug>-vN` / `<slug>-current`; slugs
  # use underscores, names hyphens.
  def vm_name_to_slug(name) do
    name
    |> String.replace(~r/-[0-9a-f]{12}$/, "")
    |> String.replace(~r/-v\d+$/, "")
    |> String.replace(~r/-current$/, "")
    |> String.replace("-", "_")
  end

  defp schedule_poll do
    Process.send_after(self(), :poll, @poll_interval)
  end
end
