defmodule Fusebox.HostLoad do
  @moduledoc """
  Host load admission gate for bare-metal self-deploys (B-099).

  ## Why this exists

  The 2026-06-06 control-plane incident was *ignited* by a fusebox self-deploy
  that landed while the host was already saturated by the B-094 per-node
  indexing storm (load ~24 on 8 cores). A control-plane daemon that restarts
  itself when the host can't bring it back cleanly is what turned one deploy
  into a storm (B-097): the fire-and-forget primary restart couldn't be verified
  under load → the reconciler re-deployed → loop → Patroni self-demote (B-098) →
  ops-center 500s.

  B-097 makes the self-deploy *survivable* under load. This is the cheap
  defense-in-depth *before* that: a control-plane component should not **choose**
  to restart itself into a host that is already too loaded to bring it back. The
  gate **defers** — it does not abandon. A deferred deploy returns a clean
  `{:error, {:host_busy, …}}` from the restart step, which surfaces as the swap
  error on `/drift` and is retried on the reconciler's next tick; once load
  subsides the gate passes and the deploy proceeds with no operator action.

  ## The threshold

  `loadavg_1m > deploy_load_factor × cpu_count`. Default factor `1.5` — on an
  8-core host that defers above load 12, which blocks *pathological* saturation
  (the incident hit ~24) without tripping on normal busy. Override:

      config :fusebox, :deploy_load_factor, 1.5
      config :fusebox, :deploy_load_gate_disabled, false   # emergency force

  Fail-open by construction: if `/proc/loadavg` can't be read, the gate admits
  (a missing reading must never wedge deploys).
  """

  require Logger

  @default_load_factor 1.5

  @doc "1-minute load average from /proc/loadavg, or nil if unreadable."
  @spec loadavg_1m() :: float() | nil
  def loadavg_1m do
    case File.read("/proc/loadavg") do
      {:ok, content} ->
        content
        |> String.split(" ", parts: 2)
        |> List.first("")
        |> Float.parse()
        |> case do
          {f, _} -> f
          :error -> nil
        end

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  @doc "Logical CPU count as the BEAM sees it (no shell-out). Always >= 1."
  @spec cpu_count() :: pos_integer()
  def cpu_count do
    available = :erlang.system_info(:logical_processors_available)

    cond do
      is_integer(available) and available > 0 ->
        available

      true ->
        case :erlang.system_info(:logical_processors) do
          n when is_integer(n) and n > 0 -> n
          _ -> 1
        end
    end
  end

  @spec load_factor() :: float()
  def load_factor, do: Application.get_env(:fusebox, :deploy_load_factor, @default_load_factor)

  @spec gate_disabled?() :: boolean()
  def gate_disabled?,
    do: Application.get_env(:fusebox, :deploy_load_gate_disabled, false) == true

  @doc """
  Admit or defer a self-deploy restart based on current host load.

  Returns `:ok` to proceed, or `{:error, {:host_busy, metadata}}` to defer.
  Pure decision is in `decide/4` for testability.
  """
  @spec admit_deploy() :: :ok | {:error, {:host_busy, map()}}
  def admit_deploy do
    decide(loadavg_1m(), cpu_count(), load_factor(), gate_disabled?())
  end

  @doc """
  Pure admission decision. Split out so it is unit-testable without /proc.

  - gate disabled → always `:ok` (emergency override)
  - load unreadable (`nil`) → `:ok` (fail-open)
  - `load > factor × cores` → defer
  - otherwise → `:ok`
  """
  @spec decide(float() | nil, pos_integer(), float(), boolean()) ::
          :ok | {:error, {:host_busy, map()}}
  def decide(_load, _cores, _factor, true = _disabled), do: :ok
  def decide(nil, _cores, _factor, _disabled), do: :ok

  def decide(load, cores, factor, _disabled) when is_number(load) do
    threshold = factor * cores

    if load > threshold do
      {:error,
       {:host_busy, %{loadavg_1m: load, cores: cores, load_factor: factor, threshold: threshold}}}
    else
      :ok
    end
  end
end
