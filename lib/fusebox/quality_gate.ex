defmodule Fusebox.QualityGate do
  @moduledoc """
  fusebox's quality gate: the phase layout and the standalone steps.

  The shared runner (`OpsCenter.Runtime.QualityGate`) owns the machinery;
  this module is the repo-specific part — which steps run, in which
  phases, and what the gate does when a step fails.

  ## Phases

    1. `compile` — alone (the only globally blocking step)
    2. the source checks, in parallel (`format`)
    3. the full suite ALONE (825 tests)

  fusebox is critical infra (the VM host daemon): a green gate is the
  precondition for the AutoMerge code lane to merge agent PRs here, and
  the deploy-time swap health gates + RollbackWatch are the net behind
  it.

  NOTE: the runner's `default_phases(:fusebox)` is deliberately absent —
  this repo passes its steps explicitly, so the gate works even when the
  runner is pinned to an older ref that predates fusebox.
  """

  alias Fusebox.Steps.Compile
  alias Fusebox.Steps.Format
  alias Fusebox.Steps.Test
  alias OpsCenter.Runtime.QualityGate.Best

  # B-4751: the fleet Best denominator with this repo's delegating
  # Compile/Format/Test in their canonical slots.
  @steps [Compile, Format] ++
           (Best.dev_checks() -- [OpsCenter.Runtime.QualityGate.Steps.Format]) ++ [Test]

  @doc "The gate: all phases."
  def gate(opts \\ []) do
    OpsCenter.Runtime.QualityGate.run(
      :fusebox,
      Keyword.merge([steps: @steps, auditor: OpsCenter.Runtime.QualityGate.Auditor], opts)
    )
  end

  @doc "The fixable steps: mechanical repairs only (format)."
  def fixable_steps, do: [Fusebox.Steps.Format]

  @doc """
  Repair what can be repaired mechanically, then report what changed.
  """
  def fix(opts \\ []) do
    OpsCenter.Runtime.QualityGate.fix(:fusebox, Keyword.merge([steps: fixable_steps()], opts))
  end

  @doc """
  Publish the gate report (gate-report.json + the ops-center/quality-gate commit
  status on the pushed head).
  """
  def publish(result, opts \\ []) do
    {:ok, path} =
      OpsCenter.Runtime.QualityGate.Report.write(result, Keyword.merge([repo: "fusebox"], opts))

    {path, OpsCenter.Runtime.QualityGate.Report.attest(result.log_dir, opts)}
  end

  @doc """
  Attest the last gate run of this checkout (`scripts/quality.sh attest`).
  """
  def attest(opts \\ []) do
    cwd = Keyword.get(opts, :cwd, File.cwd!())

    OpsCenter.Runtime.QualityGate.Report.attest(
      OpsCenter.Runtime.QualityGate.default_log_dir(cwd),
      opts
    )
  end

  @doc "Help text for scripts/quality.sh help."
  def help do
    """
    fusebox quality gate (B-2827).

    scripts/quality.sh gate    — run the full gate (Best denominator + test)
    scripts/quality.sh attest  — post the last gate report as a commit status
    scripts/quality.sh fix     — apply the mechanical fixes (format)
    scripts/quality.sh help    — this text

    The gate is the ONLY approval the AutoMerge code lane needs on fusebox
    agent PRs; the deploy-time swap health gates and RollbackWatch are the
    net behind it.
    """
  end
end
