defmodule Fusebox.Steps.Format do
  @moduledoc """
  Quality gate step: apply `mix format` (report rewrites).

  Delegates to the canonical shared implementation (B-4751). Note the
  semantics change from this repo's original check-only step: like
  ops-center, the gate now applies formatting and reports the rewritten
  files instead of failing red for style; syntax errors still fail.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.Format.run(opts)

  @impl true
  def fix(opts), do: OpsCenter.Runtime.QualityGate.Steps.Format.fix(opts)
end
