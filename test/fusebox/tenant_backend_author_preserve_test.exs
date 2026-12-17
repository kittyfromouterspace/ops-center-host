defmodule Fusebox.TenantBackendAuthorPreserveTest do
  @moduledoc """
  B-605 pre-activation: peer-RPC-failure PRESERVATION for the B-603 static-edge
  slot sync. On an INCOMPLETE cluster scan (a peer fusebox RPC blip), the desired
  slot set must PRESERVE the currently-assigned slot addresses so a blip can never
  release the peer's healthy slots — only a COMPLETE scan may release.
  """
  use ExUnit.Case, async: true

  alias Fusebox.TenantBackendAuthor, as: TBA

  test "complete scan → desired is exactly the cluster IPs (releases a gone peer IP)" do
    # peer swapped .12 → .13; a complete scan sees only the live set, so the stale
    # .12 slot is free to be released by plan_slots.
    assert TBA.desired_slot_ips(
             ["10.1.4.10", "10.1.5.13"],
             ["10.1.4.10", "10.1.5.12"],
             true
           ) ==
             ["10.1.4.10", "10.1.5.13"]
  end

  test "incomplete scan → desired preserves currently-assigned peer slot (no release)" do
    # peer RPC blipped: cluster only shows the LOCAL VM (.10); the peer slot (.12)
    # is still assigned and healthy. Union keeps it so plan_slots computes no
    # release for it.
    desired =
      TBA.desired_slot_ips(["10.1.4.10"], ["10.1.4.10", "10.1.5.12"], false)

    assert Enum.sort(desired) == ["10.1.4.10", "10.1.5.12"]
  end

  test "incomplete scan still ADDS a new local IP while preserving the peer slot" do
    # local swap brought up .11 during a peer blip: we add .11 AND keep the peer .12.
    desired =
      TBA.desired_slot_ips(
        ["10.1.4.10", "10.1.4.11"],
        ["10.1.4.10", "10.1.5.12"],
        false
      )

    assert Enum.sort(desired) == ["10.1.4.10", "10.1.4.11", "10.1.5.12"]
  end

  test "incomplete scan dedups an IP present in both cluster and current" do
    assert TBA.desired_slot_ips(["10.1.4.10"], ["10.1.4.10"], false) == [
             "10.1.4.10"
           ]
  end

  test "incomplete scan with no current slots → just the cluster IPs" do
    assert TBA.desired_slot_ips(["10.1.4.10"], [], false) == ["10.1.4.10"]
  end
end
