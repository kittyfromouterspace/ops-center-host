defmodule Fusebox.LockManager do
  @moduledoc """
  Named operation locks with monitor-based auto-release.

  Provides named locks to prevent concurrent operations from conflicting.
  Locks are held by a caller PID and monitored. If the caller crashes
  (or the remote node disconnects), the lock is automatically released.

  Additionally, a lock held longer than its stale TTL is force-released on a
  periodic timer. This prevents hung remote RPCs or missed `:DOWN` messages
  from deadlocking the system indefinitely. The TTL is 120 s unless the
  acquirer passes `stale_after_ms:` (B-5299): a control-plane operation that
  restarts a VM legitimately holds its lock for minutes, and force-releasing
  it mid-restart let a second operation in.

  Lock names follow the convention:
    {:vm, "my-app-v123"}     - VM lifecycle operations
    {:image, "/path/to/img"} - Image inject/prebake
    {:deploy, "my-app"}      - Entire deploy pipeline
  """
  use GenServer

  require Logger

  # Locks held longer than this are considered stale and force-released,
  # unless the acquirer passed its own `stale_after_ms:`.
  @stale_lock_ttl_ms :timer.seconds(120)
  @check_interval_ms :timer.seconds(30)

  # Client API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Acquire a named lock. Blocks until available or timeout.

  Returns {:ok, ref} on success where ref is used to release the lock.
  Returns {:error, :timeout} if the lock cannot be acquired within the timeout.

  Options: `stale_after_ms:` how long the lock may be held before the stale
  check force-releases it (default 120 s).
  """
  @spec acquire(term(), pos_integer(), keyword()) :: {:ok, reference()} | {:error, :timeout}
  def acquire(name, timeout \\ 30_000, opts \\ []) do
    ref = make_ref()
    ttl = Keyword.get(opts, :stale_after_ms, @stale_lock_ttl_ms)

    try do
      GenServer.call(__MODULE__, {:acquire, name, ref, self(), ttl}, timeout)
    catch
      :exit, {:timeout, _} ->
        holder_info =
          try do
            GenServer.call(__MODULE__, {:lock_info, name}, 1_000)
          catch
            :exit, _ -> :unknown
          end

        :telemetry.execute([:fusebox, :lock, :timeout], %{}, %{name: name})

        Logger.warning("Lock timeout",
          lock: inspect(name),
          waited_ms: timeout,
          holder: inspect(holder_info)
        )

        {:error, :timeout}
    end
  end

  @doc "Release a previously acquired lock."
  @spec release(reference()) :: :ok
  def release(ref) when is_reference(ref) do
    GenServer.cast(__MODULE__, {:release, ref})
  end

  @doc """
  Execute a function while holding a named lock.

  Acquires the lock, executes the function, then releases the lock.
  The lock is released even if the function raises.
  """
  @spec with_lock(term(), pos_integer(), (-> term())) :: term() | {:error, :timeout}
  def with_lock(name, timeout \\ 30_000, fun) when is_function(fun, 0) do
    with_lock(name, timeout, [], fun)
  end

  @doc "As `with_lock/3`, with `acquire/3`'s options (`stale_after_ms:`)."
  @spec with_lock(term(), pos_integer(), keyword(), (-> term())) :: term() | {:error, :timeout}
  def with_lock(name, timeout, opts, fun) when is_list(opts) and is_function(fun, 0) do
    case acquire(name, timeout, opts) do
      {:ok, ref} ->
        try do
          fun.()
        after
          release(ref)
        end

      {:error, :timeout} ->
        {:error, :timeout}
    end
  end

  @doc "`:free`, or the holder, how long it has held the lock, its stale TTL and the waiters."
  @spec lock_info(term()) :: :free | map()
  def lock_info(name), do: GenServer.call(__MODULE__, {:lock_info, name})

  # Server callbacks

  @impl true
  def init(_opts) do
    schedule_check()

    {:ok,
     %{
       # name => {holder_pid, lock_ref, monitor_ref, held_since, stale_after_ms}
       locks: %{},
       # ref => name (for release lookup)
       refs: %{},
       # name => [{pid, ref, from, stale_after_ms}] (waiting callers)
       waiters: %{}
     }}
  end

  @impl true
  def handle_call({:acquire, name, ref, pid, ttl}, from, state) do
    case Map.get(state.locks, name) do
      nil ->
        # Lock is free, grant immediately
        mon_ref = Process.monitor(pid)
        start_time = System.monotonic_time(:microsecond)

        :telemetry.execute([:fusebox, :lock, :acquire], %{wait_time: 0}, %{name: name})

        Logger.debug("Lock acquired",
          lock: inspect(name),
          holder: inspect(pid)
        )

        new_state = %{
          state
          | locks: Map.put(state.locks, name, {pid, ref, mon_ref, start_time, ttl}),
            refs: Map.put(state.refs, ref, name)
        }

        {:reply, {:ok, ref}, new_state}

      {holder_pid, _ref, _mon, held_since, _held_ttl} ->
        # Lock is held, add to waiters
        held_ms = div(System.monotonic_time(:microsecond) - held_since, 1_000)
        waiters = Map.get(state.waiters, name, [])

        Logger.info("Lock contention",
          lock: inspect(name),
          holder: inspect(holder_pid),
          held_ms: held_ms,
          waiters: length(waiters) + 1
        )

        new_waiters = Map.put(state.waiters, name, waiters ++ [{pid, ref, from, ttl}])
        {:noreply, %{state | waiters: new_waiters}}
    end
  end

  def handle_call({:lock_info, name}, _from, state) do
    info =
      case Map.get(state.locks, name) do
        nil ->
          :free

        {holder_pid, _ref, _mon, held_since, ttl} ->
          held_ms = div(System.monotonic_time(:microsecond) - held_since, 1_000)
          waiters = length(Map.get(state.waiters, name, []))
          %{holder: holder_pid, held_ms: held_ms, stale_after_ms: ttl, waiters: waiters}
      end

    {:reply, info, state}
  end

  @impl true
  def handle_cast({:release, ref}, state) do
    {:noreply, do_release_by_ref(ref, state)}
  end

  @impl true
  def handle_info({:DOWN, _mon_ref, :process, pid, _reason}, state) do
    # Find and release all locks held by this pid
    {to_release, _remaining} =
      Enum.split_with(state.locks, fn {_name, {holder_pid, _ref, _mon, _time, _ttl}} ->
        holder_pid == pid
      end)

    new_state =
      Enum.reduce(to_release, state, fn {_name, {_pid, ref, _mon, _time, _ttl}}, acc ->
        do_release_by_ref(ref, acc)
      end)

    # Also remove this pid from any waiter lists
    new_waiters =
      Map.new(new_state.waiters, fn {name, waiters} ->
        {name, Enum.reject(waiters, fn {wpid, _ref, _from, _ttl} -> wpid == pid end)}
      end)
      |> Enum.reject(fn {_name, waiters} -> waiters == [] end)
      |> Map.new()

    {:noreply, %{new_state | waiters: new_waiters}}
  end

  @impl true
  def handle_info(:check_stale_locks, state) do
    now = System.monotonic_time(:microsecond)

    stale =
      Enum.filter(state.locks, fn {_name, {_pid, _ref, _mon, held_since, ttl}} ->
        div(now - held_since, 1_000) > ttl
      end)

    new_state =
      Enum.reduce(stale, state, fn {name, {_pid, ref, _mon, held_since, ttl}}, acc ->
        Logger.warning("LockManager: force-releasing stale lock",
          lock: inspect(name),
          held_ms: div(now - held_since, 1_000),
          stale_after_ms: ttl
        )

        do_release_by_ref(ref, acc)
      end)

    schedule_check()
    {:noreply, new_state}
  end

  defp schedule_check do
    Process.send_after(self(), :check_stale_locks, @check_interval_ms)
  end

  defp do_release_by_ref(ref, state) do
    case Map.pop(state.refs, ref) do
      {nil, _refs} ->
        state

      {name, new_refs} ->
        # Demonitor the old holder
        held_ms =
          case Map.get(state.locks, name) do
            {_pid, ^ref, mon_ref, held_since, _ttl} ->
              Process.demonitor(mon_ref, [:flush])
              div(System.monotonic_time(:microsecond) - held_since, 1_000)

            _ ->
              0
          end

        Logger.debug("Lock released",
          lock: inspect(name),
          held_ms: held_ms
        )

        new_locks = Map.delete(state.locks, name)
        new_state = %{state | locks: new_locks, refs: new_refs}

        # Grant to next waiter if any
        grant_next_waiter(name, new_state)
    end
  end

  defp grant_next_waiter(name, state) do
    case Map.get(state.waiters, name, []) do
      [] ->
        state

      [{pid, ref, from, ttl} | rest] ->
        if Process.alive?(pid) do
          mon_ref = Process.monitor(pid)
          start_time = System.monotonic_time(:microsecond)

          :telemetry.execute([:fusebox, :lock, :acquire], %{wait_time: 0}, %{name: name})

          GenServer.reply(from, {:ok, ref})

          new_waiters =
            if rest == [],
              do: Map.delete(state.waiters, name),
              else: Map.put(state.waiters, name, rest)

          %{
            state
            | locks: Map.put(state.locks, name, {pid, ref, mon_ref, start_time, ttl}),
              refs: Map.put(state.refs, ref, name),
              waiters: new_waiters
          }
        else
          # Waiter already dead, try next
          new_waiters =
            if rest == [],
              do: Map.delete(state.waiters, name),
              else: Map.put(state.waiters, name, rest)

          grant_next_waiter(name, %{state | waiters: new_waiters})
        end
    end
  end
end
