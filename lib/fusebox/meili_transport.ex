defmodule Fusebox.MeiliTransport do
  @moduledoc """
  B-302: runs ONE build→serve transport cycle **asynchronously + host-local** on the
  build box (host6), so ops_center never holds a long synchronous cross-host RPC.

  ## Why

  The B-279 transport cycle does long-running work — `meili_quiesce_build`
  (`VM.exec` into the build VM, seconds) and per-target `meili_send`
  (`zfs send -i | ssh recv`, minutes). Driving those as step-by-step **synchronous
  cross-host** RPCs (ops_center → this node) means ops_center monitors a multi-second
  call; a single dist-link blip (net-tick miss / B-173 flap) during it fires
  `:nodedown` and the cycle fails (observed 2026-06-20: short RPCs reliable, the long
  quiesce RPC `:nodedown`s, the function works fine run locally).

  So the controller now just **triggers** a cycle with a short `start_cycle/2` RPC
  (returns immediately) and **observes** completion with a short `status/0` RPC.
  All the long work runs in a Task here, on this node — it never spans the dist link.
  Single in-flight cycle (idempotent: a `start_cycle` while one runs is a no-op).

  The cycle: `quiesce → snapshot → resume → send -i to each target`. Base-aware GC
  stays controller-driven (it's short `zfs` RPCs). Mirrors the old
  `OpsCenter.ControlPlane.MeiliReplication.do_transport/1` step order exactly.
  """
  use GenServer

  alias Fusebox.ControlPlane

  require Logger

  @type target :: %{
          optional(:server) => String.t(),
          # B-767: the receiver's fusebox node, so the send can pre-flight ITS pool
          # headroom. Absent → the gate fails open (pre-B-767 behaviour).
          optional(:peer_node) => node() | nil,
          ssh_target: String.t(),
          peer_dataset: String.t(),
          from_hwm: String.t() | nil
        }

  def start_link(_opts), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  @doc """
  Start one transport cycle (async). Returns immediately:
    * `{:ok, :started}` — a cycle began,
    * `{:ok, :already_running}` — one is in flight (no-op).
  `targets` carry `ssh_target` / `peer_dataset` / `from_hwm` (the confirmed base, or
  nil for a first full send). `opts` forwarded to quiesce/resume (`:slug`).
  """
  @spec start_cycle([target()], keyword()) :: {:ok, :started | :already_running}
  def start_cycle(targets, opts \\ []) when is_list(targets),
    do: GenServer.call(__MODULE__, {:start_cycle, targets, opts})

  @doc "Observe-only cycle status: `%{phase: :idle | :running, result: term | nil, started_at: integer | nil}`. Short — safe to poll cross-host."
  @spec status() :: %{phase: :idle | :running, result: term() | nil, started_at: integer() | nil}
  def status, do: GenServer.call(__MODULE__, :status)

  @impl true
  def init(_), do: {:ok, %{phase: :idle, task: nil, result: nil, started_at: nil}}

  @impl true
  def handle_call({:start_cycle, _targets, _opts}, _from, %{phase: :running} = st),
    do: {:reply, {:ok, :already_running}, st}

  def handle_call({:start_cycle, targets, opts}, _from, st) do
    task =
      Task.Supervisor.async_nolink(Fusebox.TaskSupervisor, fn -> run_cycle(targets, opts) end)

    Logger.info("MeiliTransport: cycle started (#{length(targets)} target(s))")

    {:reply, {:ok, :started},
     %{st | phase: :running, task: task.ref, started_at: System.system_time(:second), result: nil}}
  end

  def handle_call(:status, _from, st),
    do: {:reply, Map.take(st, [:phase, :result, :started_at]), st}

  @impl true
  def handle_info({ref, result}, %{task: ref} = st) do
    Process.demonitor(ref, [:flush])
    Logger.info("MeiliTransport: cycle finished — #{inspect(result) |> String.slice(0, 200)}")
    {:noreply, %{st | phase: :idle, task: nil, result: result}}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: ref} = st) do
    Logger.error("MeiliTransport: cycle task crashed — #{inspect(reason)}")
    # Best-effort: never leave the build paused if the task died mid-quiesce.
    _ = ControlPlane.meili_resume_build([])
    {:noreply, %{st | phase: :idle, task: nil, result: {:error, {:crashed, reason}}}}
  end

  def handle_info(_msg, st), do: {:noreply, st}

  # The cycle — runs in the Task, entirely host-local. Two ways to acquire the
  # snapshot, then the same `send -i` of the delta to every target:
  #
  #   * NORMAL (`:ship`, builder idle): quiesce every writer to a clean task-queue
  #     boundary → snapshot → resume. Highest fidelity; the controller only picks
  #     this when it observed the builder idle, so the drain is near-instant.
  #   * FORCED (`opts[:live_snapshot]`, B-454 option 1): the controller is forcing
  #     a ship because serving is stale past its budget while the builder indexes
  #     continuously. A quiesce-to-zero cannot converge — or even crashes — under
  #     sustained load (the `{:quiesce_failed, ""}` freeze, 2026-07-07). ZFS/LMDB
  #     snapshots are atomic + crash-consistent regardless of in-flight writes
  #     (`Zfs.snapshot_meili/1`), so we snapshot the LIVE dataset directly, no
  #     quiesce, no build-VM rpc. A slightly-torn shard (a few docs short) is
  #     caught up by the next cycle — bounding staleness beats a perfectly-clean
  #     snapshot that never ships.
  defp run_cycle(targets, opts) do
    floor = Fusebox.Config.meili_transport_pool_floor_bytes()

    # B-2525: the snapshot lands in the meili dataset's pool, so measure that
    # one, not the Firecracker pool (`hot` vs `rpool` on host5).
    case headroom_verdict(sender_pool_pressure(), floor) do
      :ok ->
        with {:ok, hwm} <- acquire_snapshot(opts) do
          {:ok,
           %{
             hwm: hwm,
             live: Keyword.get(opts, :live_snapshot, false),
             targets: send_to_targets(targets, hwm)
           }}
        end

      {:refuse, detail} ->
        # B-622: the pool is near-full — do NOT create another @meili snapshot (that
        # only feeds the self-reinforcing disk-full wedge). Fail LOUD; the base-aware
        # GC (controller-driven, runs before this) + the B-630 host-storage backstop
        # reclaim headroom, then a later cycle proceeds.
        Logger.error(
          "MeiliTransport: REFUSED cycle — pool near-full (available=#{detail.available_bytes}B " <>
            "< floor=#{detail.floor_bytes}B on #{detail[:pool]}); NOT creating a new @meili " <>
            "snapshot (B-622). GC + B-630 backstop must reclaim headroom first."
        )

        :telemetry.execute(
          [:fusebox, :meili_transport, :refused_pool_full],
          %{available_bytes: detail.available_bytes, floor_bytes: detail.floor_bytes},
          detail
        )

        {:error, {:pool_near_full, detail}}
    end
  end

  @doc false
  defp sender_pool_pressure do
    case Fusebox.Zfs.meili_dataset() do
      ds when is_binary(ds) -> Fusebox.Zfs.pool_pressure_of(ds)
      _ -> Fusebox.Zfs.pool_pressure()
    end
  end

  # B-622 floor check (pure, public for tests). From `Fusebox.Zfs.pool_pressure/0`'s
  # result + the floor, decide whether the transport may create a new snapshot.
  # FAIL-OPEN on `:error` (can't query the pool → don't block the transport, exactly
  # as `Zfs.ensure_headroom` does for golden bakes).
  @spec headroom_verdict({:ok, map()} | :error, non_neg_integer()) :: :ok | {:refuse, map()}
  def headroom_verdict(:error, _floor), do: :ok
  def headroom_verdict({:ok, %{available_bytes: avail}}, floor) when avail >= floor, do: :ok

  def headroom_verdict({:ok, %{available_bytes: _avail} = detail}, floor),
    do: {:refuse, Map.put(detail, :floor_bytes, floor)}

  defp acquire_snapshot(opts) do
    if Keyword.get(opts, :live_snapshot, false),
      do: acquire_live_snapshot(),
      else: acquire_quiesced_snapshot(opts)
  end

  # Quiesce → snapshot → resume. Resume ALWAYS runs after a successful quiesce
  # (even if the snapshot fails) so the builder is never left wedged paused.
  defp acquire_quiesced_snapshot(opts) do
    case ControlPlane.meili_quiesce_build(opts) do
      {:ok, hwm} ->
        snap = ControlPlane.meili_snapshot(hwm)
        _ = ControlPlane.meili_resume_build(opts)

        case snap do
          {:ok, _} -> {:ok, hwm}
          {:error, reason} -> {:error, {:snapshot_failed, reason}}
        end

      {:error, reason} ->
        {:error, {:quiesce_failed, reason}}
    end
  end

  # B-454 option 1: a crash-consistent LIVE snapshot — no quiesce, no build-VM rpc,
  # so a continuously-indexing (or wedged) builder can still ship. hwm is
  # host-local + monotonic (`ControlPlane.meili_live_hwm/0`).
  defp acquire_live_snapshot do
    hwm = ControlPlane.meili_live_hwm()

    case ControlPlane.meili_snapshot(hwm) do
      {:ok, _} ->
        Logger.warning(
          "MeiliTransport: LIVE (non-quiesced) snapshot hwm=#{hwm} — builder did not quiesce; crash-consistent ship to bound serving staleness (B-454)"
        )

        {:ok, hwm}

      {:error, reason} ->
        {:error, {:snapshot_failed, reason}}
    end
  end

  defp send_to_targets(targets, hwm) do
    Enum.map(targets, fn t ->
      send_opts =
        [from_hwm: t[:from_hwm]]
        # B-767: let `send_meili` pre-flight the RECEIVER's headroom. `peer_node`
        # is how it asks (the replication SSH key is pinned to a `zfs recv`-only
        # forced command, so the ssh channel cannot answer); `peer_base_dataset`
        # is which dataset its recv-snapshot GC tier may prune. Absent → fail-open,
        # i.e. exactly the pre-B-767 behaviour.
        |> Keyword.put(:peer_node, t[:peer_node])
        |> Keyword.put(:peer_base_dataset, t.peer_dataset)
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)

      {t[:server] || t.peer_dataset,
       ControlPlane.meili_send(t.ssh_target, t.peer_dataset, hwm, send_opts)}
    end)
  end
end
