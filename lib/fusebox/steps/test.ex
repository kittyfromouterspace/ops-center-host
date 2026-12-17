defmodule Fusebox.Steps.Test do
  @moduledoc """
  Quality gate step: the full test suite.

  Delegates to `OpsCenter.Runtime.QualityGate.Steps.Test` (B-4751).
  `:haproxy_integration` stays excluded by the suite's own tagging.
  """

  @behaviour OpsCenter.Runtime.QualityGate.Step

  @impl true
  def run(opts), do: OpsCenter.Runtime.QualityGate.Steps.Test.run(opts)
end
