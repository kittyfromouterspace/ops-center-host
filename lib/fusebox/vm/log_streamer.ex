defmodule Fusebox.VM.LogStreamer do
  @moduledoc """
  Tails a VM's serial console log and streams lines to subscribers.

  Uses file position tracking to efficiently tail the log file.
  Subscribers receive `{:vm_log, vm_name, line}` messages.
  """
  use GenServer, restart: :temporary

  require Logger

  @poll_interval 500

  defstruct [:name, :log_path, :subscribers, :file_size, :timer_ref]

  def start_link(opts) do
    name = Keyword.fetch!(opts, :name)
    GenServer.start_link(__MODULE__, opts, name: via(name))
  end

  @doc "Add a subscriber PID to receive log lines."
  def add_subscriber(vm_name, pid) do
    case lookup(vm_name) do
      nil -> {:error, :not_streaming}
      streamer -> GenServer.call(streamer, {:add_subscriber, pid})
    end
  end

  @doc "Remove a subscriber PID."
  def remove_subscriber(vm_name, pid) do
    case lookup(vm_name) do
      nil -> :ok
      streamer -> GenServer.cast(streamer, {:remove_subscriber, pid})
    end
  end

  @doc "Stop streaming for a VM."
  def stop_streaming(vm_name) do
    case lookup(vm_name) do
      nil -> :ok
      streamer -> GenServer.stop(streamer, :normal)
    end
  end

  def lookup(vm_name) do
    case Registry.lookup(Fusebox.LogStreamerRegistry, vm_name) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  # Server

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    caller = Keyword.fetch!(opts, :caller)

    log_path = Path.join([Fusebox.Config.instance_dir(), name, "serial.log"])

    # Get current file size (start tailing from end)
    file_size =
      case File.stat(log_path) do
        {:ok, %{size: size}} -> size
        _ -> 0
      end

    # Monitor the initial subscriber
    Process.monitor(caller)

    state = %__MODULE__{
      name: name,
      log_path: log_path,
      subscribers: MapSet.new([caller]),
      file_size: file_size,
      timer_ref: schedule_poll()
    }

    Logger.debug("Log streaming started", vm: name, subscriber: inspect(caller))
    {:ok, state}
  end

  @impl true
  def handle_call({:add_subscriber, pid}, _from, state) do
    Process.monitor(pid)
    new_subs = MapSet.put(state.subscribers, pid)
    {:reply, :ok, %{state | subscribers: new_subs}}
  end

  @impl true
  def handle_cast({:remove_subscriber, pid}, state) do
    new_subs = MapSet.delete(state.subscribers, pid)

    if MapSet.size(new_subs) == 0 do
      {:stop, :normal, state}
    else
      {:noreply, %{state | subscribers: new_subs}}
    end
  end

  @impl true
  def handle_info(:poll, state) do
    new_state = check_for_new_content(state)
    timer_ref = schedule_poll()
    {:noreply, %{new_state | timer_ref: timer_ref}}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    new_subs = MapSet.delete(state.subscribers, pid)

    if MapSet.size(new_subs) == 0 do
      {:stop, :normal, state}
    else
      {:noreply, %{state | subscribers: new_subs}}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
    :ok
  end

  # Private

  defp check_for_new_content(state) do
    case File.stat(state.log_path) do
      {:ok, %{size: new_size}} when new_size > state.file_size ->
        case File.open(state.log_path, [:read, :binary]) do
          {:ok, device} ->
            # Guest-controlled file: never read more than 256 KiB per tick.
            start = max(state.file_size, new_size - 256 * 1024)
            :file.position(device, start)
            new_content = IO.binread(device, new_size - start)
            File.close(device)

            if is_binary(new_content) do
              lines = String.split(new_content, "\n", trim: true)

              for line <- lines, subscriber <- state.subscribers do
                send(subscriber, {:vm_log, state.name, line})
              end
            end

            %{state | file_size: new_size}

          {:error, _} ->
            state
        end

      _ ->
        state
    end
  end

  defp schedule_poll do
    Process.send_after(self(), :poll, @poll_interval)
  end

  defp via(name) do
    {:via, Registry, {Fusebox.LogStreamerRegistry, name}}
  end
end
