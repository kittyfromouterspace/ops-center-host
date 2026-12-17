defmodule Fusebox.OpsCenterBackendPump do
  @moduledoc """
  B-087: periodically (re)author the `be_ops_center` HAProxy backend from
  Fusebox cluster ground truth, so it stays symmetric on both edges and
  self-heals without depending on the OpsCenter `HAProxyDeriver` or
  heartbeat-sourced `observed_ip`.

  Runs on every bare-metal host. Each tick calls
  `Fusebox.HAProxy.register_ops_center_cluster/0`, which scans the local kernel
  for running ops_center VMs and RPCs the peer fusebox for its own, then writes
  the backend (a no-op when nothing changed). This is the steady-state writer of
  `be_ops_center`; `start_vm_for_version` also calls the same primitive the
  instant a new ops_center VM boots, so the edge repoints with no heartbeat
  round-trip — closing the 2026-06-09 self-deploy stale-backend window
  (manifest §2.8 amendment; [[B-142]] / B-087).

  Crash-safe: a tick that raises/throws is logged and the next tick is still
  scheduled. The HAProxy write itself is idempotent and validate-before-reload.
  """

  use GenServer

  require Logger

  @interval_ms :timer.seconds(30)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @interval_ms)
    schedule(interval)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    pump_safe()
    schedule(interval)
    {:noreply, state}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  defp pump_safe do
    # B-264: the `be_ops_center` backend is authored only where HAProxy serves.
    # A build-only host (`build_hosts`, e.g. host6) has no `/etc/haproxy`, so
    # register_ops_center_cluster/0 raised File.Error(:eacces) every tick. Skip
    # cleanly on such hosts; serving hosts (compute) are unaffected.
    if haproxy_host?() do
      case Fusebox.HAProxy.register_ops_center_cluster() do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning("OpsCenterBackendPump: register failed #{inspect(reason)}")
      end
    else
      :ok
    end
  rescue
    e -> Logger.warning("OpsCenterBackendPump: tick crashed #{inspect(e)}")
  catch
    kind, reason -> Logger.warning("OpsCenterBackendPump: tick threw #{kind} #{inspect(reason)}")
  end

  # A host runs HAProxy iff /etc/haproxy exists (the haproxy role provisions it on
  # serving/compute hosts; build_hosts have none). B-264.
  defp haproxy_host?, do: File.dir?("/etc/haproxy")
end
