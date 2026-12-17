defmodule Fusebox.Steps.Compile do
  @moduledoc """
  Quality gate step: compile with warnings-as-errors.

  The only globally blocking step.

  Delegates to the canonical shared implementation
  (`OpsCenter.Runtime.QualityGate.Steps.Compile`, B-4751).
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.Compile.run(opts)
end
