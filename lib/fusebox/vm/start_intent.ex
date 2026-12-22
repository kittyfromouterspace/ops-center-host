defmodule Fusebox.VM.StartIntent do
  @moduledoc """
  Durable in-flight cold-start intent (B-097 #3).

  ## Why this exists

  `recovery.json` is written only once a VM reaches `:running`
  (`Fusebox.VM.Instance.save_recovery_state/1`). A VM whose cold start is
  *interrupted before it finishes booting* — the rootfs copy, env injection,
  firecracker boot, ~2–3 min of BEAM + deps — therefore leaves **no**
  `recovery.json` and **no** running systemd scope. Neither `Fusebox.Autostart`
  phase 0 (adopt running scopes) nor phase 1 (fresh-start from `recovery.json`)
  can see it, so it stays *silently absent* across a fusebox restart.

  That is exactly how build_agent stayed down through every fusebox restart in
  the 2026-06-06 storm: it was mid recreate-swap (old VM stopped, new VM cold
  start in flight), and each fusebox restart (often a `TimeoutStopSec` SIGKILL,
  so `terminate/2` never ran) interrupted the boot before it completed.

  This module persists the start opts to `<instance_dir>/<name>/start_intent.json`
  **at the very beginning of a cold start** — before the expensive copy, and
  independent of `terminate/2` running — so the intent survives even a SIGKILLed
  fusebox. `Fusebox.Autostart` then finishes interrupted boots from these markers
  (manifest §1.5 / playbook P3: desired state re-derivable from disk, never lost
  to a process death).

  ## Lifecycle

      cold start begins  → record/2  (attempts := prior + 1)
      VM reaches :running → clear/1   (recovery.json is now the durable marker)
      explicit stop       → clear/1   (operator/reconciler said stop; do NOT relaunch)
      fusebox restart     → Autostart list_pending/2 → relaunch (bounded) or abandon/3

  The attempt counter carries across restarts because `record/2` increments any
  existing intent rather than resetting it. After `max_attempts/0` interrupted
  boots the intent is **abandoned** (renamed to a `.failed` marker + logged at
  `:error` + telemetry), so a VM that can never boot is *explicitly failed*,
  never silently retried forever (the cold-start churn was itself a load
  amplifier in the storm).
  """

  require Logger

  @filename "start_intent.json"
  @failed_filename "start_intent.failed.json"

  # An intent older than this is the reconciler's problem, not ours — it has had
  # ample time to re-dispatch. Mirrors the recovery.json staleness window.
  @max_age_seconds 3_600

  # Boot attempts (across fusebox restarts) before a pending intent is abandoned.
  # B-099 (load gate) + B-097 #1 (SelfRestartGuard) bound the restart rate, so a
  # genuinely-bootable VM converges well within this; a never-bootable one stops
  # churning the host.
  @max_attempts 5

  # Opt keys persisted for a faithful relaunch. Superset of every key the cold
  # start paths pass to `Fusebox.VM.start/2` (`ControlPlane.DefaultAdapter.start_vm`,
  # the orchestrator). All JSON-safe scalars.
  @persisted_keys [
    :image,
    :env_file,
    :memory,
    :cpu,
    :boot_timeout,
    :ip,
    :persistent,
    :cluster_bridge,
    :cluster_ip,
    :sidecar_drive,
    # B-5179: whether the console leaves the host (the control plane's call).
    :console_logs,
    :network_id,
    :created_at
  ]

  @doc "Boot attempts before a pending intent is abandoned."
  @spec max_attempts() :: pos_integer()
  def max_attempts, do: @max_attempts

  @doc """
  Record (or re-record) the in-flight cold-start intent for `name`.

  Increments the attempt counter against any existing intent so the count
  survives across fusebox restarts. Best-effort: a write failure is logged and
  swallowed — never block a boot on the marker.
  """
  @spec record(String.t(), keyword(), DateTime.t()) :: :ok
  def record(name, opts, now \\ DateTime.utc_now()) do
    path = path_for(name)
    prior_attempts = read_raw(path)["attempts"] || 0

    payload = %{
      "name" => name,
      "opts" => persist_opts(opts),
      "attempts" => prior_attempts + 1,
      "saved_at" => DateTime.to_iso8601(now)
    }

    File.mkdir_p(Path.dirname(path))
    File.write!(path, Jason.encode!(payload))
    :ok
  rescue
    e ->
      Logger.warning("StartIntent: could not record intent for #{name}: #{Exception.message(e)}")
      :ok
  end

  @doc "Clear the intent for `name` (VM is up, or was explicitly stopped)."
  @spec clear(String.t()) :: :ok
  def clear(name) do
    File.rm(path_for(name))
    :ok
  rescue
    _ -> :ok
  end

  @doc """
  List pending cold-start intents under `instance_dir` that are still fresh.

  Returns `[%{name: String.t(), attempts: pos_integer(), opts: keyword()}]` with
  `opts` ready to hand to `Fusebox.VM.start/2`. Stale intents (older than the
  freshness window) are deleted from disk and excluded.
  """
  @spec list_pending(String.t(), DateTime.t()) :: [map()]
  def list_pending(instance_dir \\ Fusebox.Config.instance_dir(), now \\ DateTime.utc_now()) do
    case File.ls(instance_dir) do
      {:ok, dirs} ->
        Enum.flat_map(dirs, fn dir ->
          path = Path.join([instance_dir, dir, @filename])

          case load(path, now) do
            {:ok, intent} ->
              [intent]

            :stale ->
              Logger.info("StartIntent: discarding stale intent", path: path)
              File.rm(path)
              []

            :none ->
              []
          end
        end)

      _ ->
        []
    end
  end

  @doc """
  Decide whether a pending intent should be relaunched or abandoned, given its
  attempt count. Pure.
  """
  @spec decide(non_neg_integer()) :: :relaunch | {:abandon, term()}
  def decide(attempts) when attempts >= @max_attempts,
    do: {:abandon, {:max_attempts_exceeded, attempts}}

  def decide(_attempts), do: :relaunch

  @doc """
  Abandon a pending intent: move it to a `.failed` marker, log at `:error`, and
  emit telemetry so the give-up is *explicit and visible*, not a silent drop.
  """
  @spec abandon(String.t(), term()) :: :ok
  def abandon(name, reason) do
    live = path_for(name)
    failed = Path.join(Path.dirname(live), @failed_filename)

    File.rename(live, failed)

    Logger.error(
      "StartIntent: abandoning interrupted cold start for #{name} after " <>
        "#{@max_attempts} attempts (#{inspect(reason)}). Marker: #{failed}. " <>
        "This VM never finished booting across restarts — investigate the image/env/sidecar."
    )

    :telemetry.execute([:fusebox, :vm, :start_intent_abandoned], %{attempts: @max_attempts}, %{
      name: name,
      reason: inspect(reason)
    })

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  Whether an ISO-8601 `saved_at` is older than the freshness window. Pure.
  """
  @spec stale?(String.t() | nil, DateTime.t()) :: boolean()
  def stale?(nil, _now), do: false

  def stale?(saved_at_iso, now) do
    case DateTime.from_iso8601(saved_at_iso) do
      {:ok, saved_at, _} -> DateTime.diff(now, saved_at, :second) > @max_age_seconds
      _ -> false
    end
  end

  # ── internals ─────────────────────────────────────────────────────────

  @doc false
  def path_for(name) do
    Path.join([Fusebox.Config.instance_dir(), name, @filename])
  end

  defp load(path, now) do
    case read_raw(path) do
      raw when map_size(raw) == 0 ->
        :none

      raw ->
        if stale?(raw["saved_at"], now) do
          :stale
        else
          {:ok,
           %{
             name: raw["name"],
             attempts: raw["attempts"] || 1,
             opts: restore_opts(raw["opts"] || %{})
           }}
        end
    end
  end

  defp read_raw(path) do
    with {:ok, json} <- File.read(path),
         {:ok, %{} = data} <- Jason.decode(json) do
      data
    else
      _ -> %{}
    end
  end

  defp persist_opts(opts) do
    opts
    |> Keyword.take(@persisted_keys)
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
  end

  defp restore_opts(opts_map) do
    Enum.flat_map(@persisted_keys, fn key ->
      case Map.fetch(opts_map, Atom.to_string(key)) do
        {:ok, value} -> [{key, value}]
        :error -> []
      end
    end)
  end
end
