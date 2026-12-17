defmodule Fusebox.SelfRestartGuard do
  @moduledoc """
  Single-flight + circuit-break for the fusebox self-restart (B-097 #1, #5).

  ## Why this exists

  On 2026-06-06 a fusebox self-deploy under host load became a storm: the primary
  restart is fire-and-forget ("the next reconciler tick verifies"), and under load
  that verify timed out, so the reconciler re-issued the deploy → another
  `systemd-run … restart fusebox` → **~13 restarts in 10 min**. Each restart blanked
  the control plane and tipped Patroni into a self-demote ([[B-098]]).

  This guard makes the self-restart **single-flight** and **bounded**:

  - **Single-flight (cooldown).** Once a self-restart is scheduled, any further
    self-restart within `#{90}s` is refused — there is already one in flight; the
    reconciler re-issuing the deploy does not stack another restart.
  - **Circuit-break.** If `#{5}` self-restarts have been scheduled within the last
    `#{10}` minutes, refuse and surface a *stable* failure (`:circuit_open`) instead
    of looping. An operator sees a steady error on `/drift` + the
    `FuseboxRestartStorm` alert ([[B-101]]) rather than a runaway.

  ## Why a file, not memory

  The whole point is to survive the very restart being gated: the new fusebox BEAM
  must remember that it *just* restarted so it doesn't immediately restart again
  while a slow post-restart verify is still pending. In-memory state dies with the
  old BEAM, so the log of recent restart timestamps lives on disk
  (`Application.get_env(:fusebox, :self_restart_log)`, default under the instance
  dir). It is pruned to the window on every read, so it self-bounds; persistence
  across a host reboot is harmless (a reboot requests no restart, and the window
  empties in `#{10}` minutes).
  """

  require Logger

  @cooldown_ms :timer.seconds(90)
  @window_ms :timer.minutes(10)
  @circuit_break_count 5

  @doc """
  Admit or refuse a self-restart given the recent restart history on disk.

  Returns `:ok` (history recorded, proceed) or `{:error, reason}` where reason is
  `{:self_restart_in_flight, meta}` (cooldown) or `{:self_restart_circuit_open,
  meta}` (too many in the window). On `:ok` the current time is appended to the log.
  """
  @spec admit(integer()) :: :ok | {:error, term()}
  def admit(now_ms \\ System.os_time(:millisecond)) do
    path = log_path()
    recent = read_recent(path, now_ms)

    case decide(recent, now_ms) do
      :ok ->
        write(path, recent ++ [now_ms])
        :ok

      {:error, _} = err ->
        log_refusal(err, recent)
        err
    end
  end

  @doc """
  Pure decision over the recent (already window-pruned) restart timestamps and the
  current time. Split out for testability.

  Circuit-break takes precedence over cooldown — if we're already looping, say so.
  """
  @spec decide([integer()], integer()) :: :ok | {:error, term()}
  def decide(recent, now_ms) when is_list(recent) do
    cond do
      length(recent) >= @circuit_break_count ->
        {:error,
         {:self_restart_circuit_open,
          %{count: length(recent), window_ms: @window_ms, limit: @circuit_break_count}}}

      cooldown_active?(recent, now_ms) ->
        last = List.last(recent)
        {:error, {:self_restart_in_flight, %{since_ms: now_ms - last, cooldown_ms: @cooldown_ms}}}

      true ->
        :ok
    end
  end

  defp cooldown_active?([], _now_ms), do: false

  defp cooldown_active?(recent, now_ms) do
    now_ms - List.last(recent) < @cooldown_ms
  end

  # ── disk-backed log ───────────────────────────────────────────────────

  @doc "Path of the self-restart timestamp log (newline-separated epoch ms)."
  @spec log_path() :: String.t()
  def log_path do
    Application.get_env(:fusebox, :self_restart_log) ||
      Path.join(
        Application.get_env(:fusebox, :instance_dir, "/var/lib/firecracker/instances"),
        "self-restart.log"
      )
  end

  # Read the log, parse epoch-ms lines, drop anything older than the window.
  @spec read_recent(String.t(), integer()) :: [integer()]
  defp read_recent(path, now_ms) do
    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split("\n", trim: true)
        |> Enum.flat_map(fn line ->
          case Integer.parse(String.trim(line)) do
            {ts, _} -> [ts]
            :error -> []
          end
        end)
        |> Enum.filter(&(now_ms - &1 < @window_ms))
        |> Enum.sort()

      _ ->
        []
    end
  end

  defp write(path, timestamps) do
    File.mkdir_p(Path.dirname(path))
    File.write(path, Enum.map_join(timestamps, "\n", &Integer.to_string/1))
  rescue
    e ->
      Logger.warning("SelfRestartGuard: could not persist log: #{Exception.message(e)}")
      :ok
  end

  defp log_refusal({:error, {:self_restart_circuit_open, meta}}, _recent) do
    Logger.error(
      "SelfRestartGuard: circuit OPEN — #{meta.count} self-restarts in the last " <>
        "#{div(meta.window_ms, 60_000)}m (>=#{meta.limit}). Refusing further self-restarts; " <>
        "this is the B-097 storm guard. Investigate via the FuseboxRestartStorm alert + runbook."
    )
  end

  defp log_refusal({:error, {:self_restart_in_flight, meta}}, _recent) do
    Logger.warning(
      "SelfRestartGuard: a self-restart was scheduled #{meta.since_ms}ms ago " <>
        "(cooldown #{meta.cooldown_ms}ms) — one is already in flight; not stacking another."
    )
  end
end
