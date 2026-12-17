defmodule Fusebox.VM.InstanceFsckDispositionTest do
  @moduledoc """
  B-482: a sidecar `e2fsck -p` that exits 4 ("errors left uncorrected — RUN fsck
  MANUALLY") must escalate to a forced `-fy` repair, not strand the VM. Sidecars
  are reconstructible, and the wedge cost a ~10h ingest outage twice on
  2026-07-08. `fsck_disposition/1` is the pure exit-code core of that decision.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  describe "fsck_disposition/1" do
    test "clean / corrected exit codes (<4) proceed" do
      # 0 clean · 1 errors corrected · 2 corrected+reboot · 3 (1|2)
      for code <- [0, 1, 2, 3], do: assert(Instance.fsck_disposition(code) == :ok)
    end

    test "errors-left-uncorrected (4..7) escalate to -fy — the prod exit-4 wedge" do
      for code <- [4, 5, 6, 7], do: assert(Instance.fsck_disposition(code) == :escalate)
    end

    test "operational / usage / cancelled errors (>=8) fail closed — -y cannot fix them" do
      for code <- [8, 16, 32, 128], do: assert(Instance.fsck_disposition(code) == :fail)
    end
  end
end
