defmodule Fusebox.HAProxyRestartWatcher do
  @moduledoc """
  B-617: bound the static-edge haproxy-RESTART window.

  A server-template slot's socket-assigned address does NOT survive a haproxy
  RESTART. Verified on HAProxy 3.2.9: a *reload* (SIGUSR2, master-worker) keeps
  slots UP via worker inheritance, but a *restart* (fresh process — watchdog kill,
  OOM, crash, `systemctl restart`) loads the config's `0.0.0.0` default, and
  `load-server-state-from-file` cannot restore a template slot's addr. So after any
  haproxy restart the tenant backends are EMPTY until fusebox refills them over the
  runtime socket. Relying on the 30 s `TenantBackendAuthor` tick made that a ~30 s
  tenant outage (2026-07-15).

  This watcher polls haproxy's `Uptime_sec` every couple of seconds; the moment it
  sees uptime go BACKWARDS (a fresh process — a reload keeps the master's uptime
  climbing) it fires an immediate `TenantBackendAuthor.author_all/0`, cutting the
  refill latency from ~30 s to ~one poll + fill. Idempotent: `author_all` is a
  no-op when slots are already correct, so a spurious trigger is harmless.

  Only meaningful in the static edge on a haproxy host — a no-op otherwise (it
  still ticks, but never scans/refills), so it is always safe in the supervision
  tree.
  """
  use GenServer

  require Logger

  @interval_ms :timer.seconds(2)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @interval_ms)
    schedule(interval)
    {:ok, %{interval: interval, last_uptime: nil}}
  end

  @impl true
  def handle_info(:tick, state) do
    state = %{state | last_uptime: check(state.last_uptime)}
    schedule(state.interval)
    {:noreply, state}
  end

  # Compare the current haproxy uptime to the last seen; a decrease = a restart.
  # Returns the new last_uptime. Crash-safe (any failure just keeps `last`).
  @doc false
  @spec check(integer() | nil) :: integer() | nil
  def check(last) do
    case current_uptime() do
      nil ->
        last

      now when is_integer(last) and now < last ->
        Logger.warning(
          "HAProxyRestartWatcher: haproxy RESTARTED (uptime #{last}s → #{now}s) — " <>
            "server-template slots don't survive a restart; refilling now (B-617)"
        )

        _ = safe_author_all()
        now

      now ->
        now
    end
  rescue
    e ->
      Logger.warning("HAProxyRestartWatcher: tick crashed #{inspect(e)}")
      last
  end

  defp safe_author_all do
    Fusebox.TenantBackendAuthor.author_all()
  rescue
    e -> Logger.warning("HAProxyRestartWatcher: author_all crashed #{inspect(e)}")
  end

  # haproxy uptime, or nil when the static edge is off / not a haproxy host /
  # socket unreachable (all "don't watch" cases).
  defp current_uptime do
    if static_edge?() and haproxy_host?() do
      case Fusebox.HAProxyRuntime.exec("show info") do
        {:ok, out} -> parse_uptime(out)
        _ -> nil
      end
    end
  end

  # `show info` carries a `Uptime_sec: N` line.
  @doc false
  @spec parse_uptime(String.t()) :: integer() | nil
  def parse_uptime(out) when is_binary(out) do
    case Regex.run(~r/Uptime_sec:\s*(\d+)/, out) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  def parse_uptime(_), do: nil

  defp static_edge?, do: Application.get_env(:fusebox, :fusebox_static_edge, false)
  defp haproxy_host?, do: File.dir?("/etc/haproxy")
  defp schedule(ms), do: Process.send_after(self(), :tick, ms)
end
