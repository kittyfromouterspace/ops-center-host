defmodule Fusebox.RegistryReconciler do
  @moduledoc """
  B-631: reconcile the PubSub-replicated `Fusebox.VMRegistry` (bookkeeping) toward
  `Fusebox.KernelTruth` (the lowest source of truth — `/proc`), on this host.

  ## Why

  The registry is an ETS table maintained by VM lifecycle callbacks. When a
  callback is missed (shutdown race, `systemd reset-failed`, `kill -9`, a fusebox
  restart with stale persisted state) it diverges from kernel reality. On
  2026-05-03 the registry reported **phantom** VMs (in the registry, no firecracker
  process) as healthy; heartbeats pumped them as `:ok`, the OpsCenter reconciler
  converged on phantoms, and the real outage was invisible (manifest §1.4). The
  capability to see this gap has existed since then — `KernelTruth.divergence/1` —
  but nothing acted on it. This is the missing consumer.

  ## What it does (manifest §3.8 discipline)

  Each tick: OBSERVE `KernelTruth.divergence(registry_names)` → `{kernel_only,
  registry_only, both}`; SURFACE both gaps (telemetry + log, always, §1.6); then in
  `:authoritative` CONVERGE the **phantom** class — a `registry_only` name (registry
  claims it, no `/proc` process) that has persisted past `@dwell_ms` is `untrack`ed,
  making bookkeeping honest so the OpsCenter reconciler SEES the real gap and
  recreates. Each reap is VERIFIED against a re-derived divergence (never assumed).

  `kernel_only` (a running firecracker process the registry has forgotten) is the
  inverse, and since B-1059 it is CONVERGED too: past the same dwell, the VM is
  re-adopted via `Fusebox.VM.adopt_running_by_name/1` — phase-0 boot adoption,
  narrowed to those names.

  ## Why the kernel-only side stopped being "deferred"

  For a year the moduledoc said re-adoption was "deferred to a later increment"
  and the log line said `re-adopt deferred`. In practice deferred meant never,
  and on 2026-08-11 the bill came due: host4 lost all 8 VMs from the registry
  in a single step at 06:19 (having adopted them correctly at the 13:33 restart
  17 h earlier, so this was NOT a boot problem), and stayed that way. Everything
  downstream that asks the registry whether a VM exists then acted on "no":
  `stop_vm` reported reaps it never performed and leaked two VMs for 12 h and
  40 h (B-1057), and `Cleanup` judged ten running VMs dead across two hosts and
  deleted their instance directories — `recovery.json` and live api-socket
  included (B-1058).

  Surfacing a divergence is not converging it (§2.12). A reconciler that only
  ever moves the registry toward "fewer entries" cannot recover from the one
  failure that actually happened.

  ## Safety

  Two independent gates, because the two directions are not equally dangerous.

  `Application.get_env(:fusebox, :registry_reconcile_mode, :shadow)` gates the
  REAP (destructive to bookkeeping — it untracks): `:disabled` | `:shadow`
  (observe + log the intended reap, DO NOT act) | `:authoritative`. Unchanged,
  still shadow by default.

  `Application.get_env(:fusebox, :registry_readopt_mode, :authoritative)` gates
  the RE-ADOPT, and defaults to authoritative. It is restorative, not
  destructive: it re-establishes tracking for a VM the kernel confirms is
  already running, it starts nothing, and adopting a name that is already
  tracked is a no-op. The divergence it fixes has 21 h of production evidence
  behind it and every consumer of the registry is worse off while it persists.
  `:shadow` and `:disabled` remain available as off-switches.

  The `@dwell_ms` grace applies to both directions, so a momentary mid-boot or
  mid-shutdown transition is never mistaken for either a phantom or a lost VM.
  Crash-safe per tick (a fault is a logged skip).
  """

  use GenServer

  require Logger

  alias Fusebox.{KernelTruth, VMRegistry}

  @default_interval_ms :timer.seconds(30)
  # A phantom must persist this long before it is reaped — longer than any
  # legitimate boot (firecracker exec) or shutdown transition window.
  @dwell_ms :timer.minutes(2)

  # ---- lifecycle ----

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    schedule(interval)

    {:ok,
     %{
       interval: interval,
       dwell: %{},
       last_reaped: MapSet.new(),
       # B-1059: the kernel-only side keeps its own dwell clock, and remembers
       # which names it has already reported as unrecoverable so a VM whose
       # instance dir is gone is named once, not every 30 s forever.
       adopt_dwell: %{},
       reported_unrecoverable: MapSet.new()
     }}
  end

  @impl true
  def handle_info(:tick, %{interval: interval} = state) do
    state = tick_safe(state)
    schedule(interval)
    {:noreply, state}
  end

  defp schedule(ms), do: Process.send_after(self(), :tick, ms)

  # ---- tick ----

  defp tick_safe(state) do
    case mode() do
      :disabled ->
        state

      mode ->
        div = KernelTruth.divergence(registry_names())
        surface(div)

        # §3.8 verify — on the NEXT observe (untrack is an async cast, so an
        # immediate re-derive would race it): any name reaped last tick that is
        # STILL a phantom did not take. It stays open — plan_reap re-reaps it.
        escalate_stuck(div.registry_only, state.last_reaped)

        {to_reap, dwell} = plan_reap(div, state.dwell, now_ms(), @dwell_ms)

        reaped = act(mode, to_reap, div)

        # B-1059: converge the other direction. Same dwell, own mode flag.
        {to_adopt, adopt_dwell} = plan_readopt(div, state.adopt_dwell, now_ms(), @dwell_ms)
        reported = readopt(readopt_mode(), to_adopt, state.reported_unrecoverable)

        %{
          state
          | dwell: dwell,
            last_reaped: reaped,
            adopt_dwell: adopt_dwell,
            reported_unrecoverable: reported
        }
    end
  rescue
    e ->
      Logger.warning("Fusebox.RegistryReconciler tick raised (non-fatal): #{inspect(e)}")
      state
  catch
    _, _ -> state
  end

  # Pure: given a divergence, the per-name first-seen-divergent map, and now,
  # return {names_to_reap, next_dwell_map}. A `registry_only` name is reaped once
  # it has been continuously divergent for >= dwell_ms; a name no longer in
  # `registry_only` (it recovered or was already reaped) is dropped from the map so
  # a later re-divergence starts its dwell fresh.
  @doc false
  @spec plan_reap(map(), %{String.t() => integer()}, integer(), non_neg_integer()) ::
          {[String.t()], %{String.t() => integer()}}
  def plan_reap(%{registry_only: registry_only}, dwell, now, dwell_ms),
    do: plan_dwell(registry_only, dwell, now, dwell_ms)

  # B-1059: the mirror of `plan_reap/4` for the kernel-only class — a running VM
  # the registry has forgotten, ripe for re-adoption once the divergence has
  # outlasted the dwell (so a VM mid-boot, tracked a beat later, is never touched).
  @doc false
  @spec plan_readopt(map(), %{String.t() => integer()}, integer(), non_neg_integer()) ::
          {[String.t()], %{String.t() => integer()}}
  def plan_readopt(%{kernel_only: kernel_only}, dwell, now, dwell_ms),
    do: plan_dwell(kernel_only, dwell, now, dwell_ms)

  # Shared dwell accounting: a name is actionable once it has been continuously
  # divergent for >= dwell_ms; a name that left the class is dropped from the map
  # so a later re-divergence starts its clock fresh.
  defp plan_dwell(names, dwell, now, dwell_ms) do
    names = MapSet.to_list(names)

    dwell = Map.take(dwell, names)
    dwell = Enum.reduce(names, dwell, fn name, acc -> Map.put_new(acc, name, now) end)

    actionable = for name <- names, now - Map.fetch!(dwell, name) >= dwell_ms, do: name

    {actionable, dwell}
  end

  # Returns the MapSet of names actually reaped this tick (for next-tick verify).
  defp act(:authoritative, to_reap, div) do
    Enum.each(to_reap, &reap/1)
    log_kernel_only(div)
    MapSet.new(to_reap)
  rescue
    _ ->
      log_kernel_only(div)
      MapSet.new(to_reap)
  end

  defp act(_shadow, to_reap, div) do
    if to_reap != [] do
      Logger.info(
        "Fusebox.RegistryReconciler (shadow): would reap #{length(to_reap)} phantom(s) " <>
          "past dwell: #{inspect(to_reap)}"
      )
    end

    log_kernel_only(div)
    # Nothing was reaped in shadow, so nothing to verify next tick.
    MapSet.new()
  end

  defp reap(name) do
    Logger.warning(
      "Fusebox.RegistryReconciler: reaping phantom registry entry #{name} (no /proc process past dwell)"
    )

    VMRegistry.untrack(self(), name)
  end

  # B-1059: converge the kernel-only class. Returns the updated set of names
  # already reported unrecoverable, so each is named once rather than every tick.
  #
  # Adoption is VERIFIED by what `adopt_running_by_name/1` reports back, not
  # assumed from the call returning (§2.12): a name that was neither adopted nor
  # classified unrecoverable simply stays divergent and is retried next tick,
  # which is the correct outcome for a transient failure.
  defp readopt(:authoritative, [], reported), do: reported

  defp readopt(:authoritative, to_adopt, reported) do
    {adopted, unrecoverable} = Fusebox.VM.adopt_running_by_name(to_adopt)

    unless adopted == [] do
      Logger.warning(
        "Fusebox.RegistryReconciler: re-adopted #{length(adopted)} running VM(s) the registry " <>
          "had lost: #{inspect(adopted)}"
      )
    end

    report_unrecoverable(unrecoverable, reported)
  rescue
    e ->
      Logger.warning("Fusebox.RegistryReconciler: re-adopt raised (non-fatal): #{inspect(e)}")
      reported
  end

  defp readopt(_shadow, to_adopt, reported) do
    if to_adopt != [] do
      Logger.info(
        "Fusebox.RegistryReconciler (shadow): would re-adopt #{length(to_adopt)} running VM(s) " <>
          "past dwell: #{inspect(to_adopt)}"
      )
    end

    reported
  end

  # A running VM whose instance directory is gone cannot be adopted faithfully —
  # `recovery.json` carried its ip, image, memory and cluster_tap, and inventing
  # those would leak the tap on stop and misreport the VM's shape for the rest of
  # its life (B-1058 deleted exactly this for ten VMs across two hosts). Name it
  # at :error once, and leave it visibly unmanaged: its next deploy recreates the
  # directory and the adoption succeeds then.
  defp report_unrecoverable([], reported), do: reported

  defp report_unrecoverable(names, reported) do
    fresh = Enum.reject(names, &MapSet.member?(reported, &1))

    unless fresh == [] do
      Logger.error(
        "Fusebox.RegistryReconciler: cannot re-adopt #{inspect(fresh)} — running, but the " <>
          "instance dir/recovery.json is missing, so ip/image/memory/cluster_tap are " <>
          "unrecoverable. Left unmanaged deliberately; its next deploy repairs it. (B-1058)"
      )
    end

    MapSet.union(reported, MapSet.new(names))
  end

  # A name reaped on the previous tick that is STILL registry_only this tick
  # means the untrack cast did not take (registry re-broadcast it, or it is a
  # genuinely stuck entry). Surface it; plan_reap will re-issue the reap.
  defp escalate_stuck(registry_only, last_reaped) do
    stuck = MapSet.intersection(registry_only, last_reaped)

    unless MapSet.size(stuck) == 0 do
      Logger.error(
        "Fusebox.RegistryReconciler: reap did NOT take for #{inspect(MapSet.to_list(stuck))} " <>
          "(still phantom next tick) — retrying"
      )
    end
  end

  # ---- surface ----

  defp surface(%{kernel_only: k, registry_only: r}) do
    :telemetry.execute(
      [:fusebox, :registry_reconciler, :divergence],
      %{kernel_only: MapSet.size(k), registry_only: MapSet.size(r)},
      %{node: node()}
    )
  rescue
    _ -> :ok
  end

  defp log_kernel_only(%{kernel_only: k}) do
    unless MapSet.size(k) == 0 do
      Logger.warning(
        "Fusebox.RegistryReconciler: #{MapSet.size(k)} running VM(s) absent from the registry " <>
          "(kernel-only, re-adopting past dwell): #{inspect(MapSet.to_list(k))}"
      )
    end
  end

  # ---- helpers ----

  defp registry_names do
    node()
    |> VMRegistry.list_on_node()
    |> Enum.map(& &1.name)
  end

  defp mode, do: Application.get_env(:fusebox, :registry_reconcile_mode, :shadow)

  # B-1059: separate gate from the reap. Restorative, idempotent, and starts
  # nothing — see the moduledoc's Safety section for why this one defaults on.
  defp readopt_mode, do: Application.get_env(:fusebox, :registry_readopt_mode, :authoritative)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
