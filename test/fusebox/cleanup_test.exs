defmodule Fusebox.CleanupTest do
  use ExUnit.Case, async: true

  require Logger

  describe "reap_stale_vms/0 — grouping VMs by project" do
    test "ignores pool-* VMs (singletons, no version suffix)" do
      vms = [
        %{name: "pool-1", state: :running, image: "/tmp/test.ext4"},
        %{name: "pool-2", state: :running, image: "/tmp/test.ext4"}
      ]

      grouped = group_vms_for_test(vms)

      assert map_size(grouped) == 2
    end

    test "groups duplicate project VMs with version suffixes (legacy naming)" do
      vms = [
        %{name: "my-app-v20260420131822", state: :running, image: "/tmp/test.ext4"},
        %{name: "my-app-v20260420131933", state: :running, image: "/tmp/test.ext4"}
      ]

      grouped = group_vms_for_test(vms)

      assert map_size(grouped) == 1
      assert {"my-app", [_, _]} = Enum.at(grouped, 0)
    end

    test "groups duplicate project VMs with hash suffixes (current naming)" do
      # Hash-based naming was introduced after the per-project cluster-IP
      # work — VM names are `<slug>-<12 hex chars>` where the suffix is
      # derived from the artifact hash, not a timestamp.
      vms = [
        %{name: "my-app-bf37db8088fe", state: :running, image: "/tmp/test.ext4"},
        %{name: "my-app-c255559457ba", state: :running, image: "/tmp/test.ext4"}
      ]

      grouped = group_vms_for_test(vms)

      assert map_size(grouped) == 1
      assert {"my-app", [_, _]} = Enum.at(grouped, 0)
    end

    test "ignores non-running VMs" do
      vms = [
        %{name: "my-app-v20260420131822", state: :stopped, image: "/tmp/test.ext4"},
        %{name: "my-app-v20260420131933", state: :running, image: "/tmp/test.ext4"}
      ]

      grouped = group_vms_for_test(vms)

      assert map_size(grouped) == 1
      assert {"my-app", [_]} = Enum.at(grouped, 0)
    end
  end

  describe "stop_stale_versions/2 — temporal ordering via created_at" do
    # With stop_existing: false + B-013 abandonment, orphan VMs accumulate
    # when swaps are abandoned. The reaper uses created_at (derived from
    # recovery.json saved_at) to identify the newest VM and safely stop
    # older duplicates past a 15-minute grace period.

    test "does NOT reap when all duplicates are within grace period" do
      now = System.os_time(:millisecond)

      vms = [
        %{name: "my-app-old", state: :running, created_at: now - :timer.minutes(5)},
        %{name: "my-app-new", state: :running, created_at: now - :timer.minutes(1)}
      ]

      # Both VMs are < 15 min old — normal phased swap in progress.
      assert decide_reaps("my-app", vms) == []
    end

    test "reaps VMs older than grace period once newest is app-healthy" do
      now = System.os_time(:millisecond)

      vms = [
        %{name: "my-app-orphan-1", state: :running, created_at: now - :timer.minutes(20)},
        %{name: "my-app-orphan-2", state: :running, created_at: now - :timer.minutes(30)},
        %{name: "my-app-newest", state: :app_ready, created_at: now - :timer.minutes(2)}
      ]

      # Newest is :app_ready → established → the two > 15 min orphans are reaped.
      reaped = decide_reaps("my-app", vms)
      assert "my-app-orphan-1" in reaped
      assert "my-app-orphan-2" in reaped
      refute "my-app-newest" in reaped
    end

    test "B-325: does NOT reap a serving old VM while the newest is still booting" do
      now = System.os_time(:millisecond)

      # The 2026-06-21 incident shape: a long-serving previous-version VM plus a
      # freshly-booted replacement that has NOT yet passed its health gate. The
      # reaper must hold, not stop the only serving VM.
      vms = [
        %{name: "my-app-serving", state: :running, created_at: now - :timer.minutes(91)},
        %{name: "my-app-newest", state: :running, created_at: now - :timer.minutes(2)}
      ]

      assert decide_reaps("my-app", vms) == []
    end

    test "reaps single orphan when newest is app-healthy" do
      now = System.os_time(:millisecond)

      vms = [
        %{name: "my-app-old", state: :running, created_at: now - :timer.minutes(20)},
        %{name: "my-app-new", state: :app_ready, created_at: now - :timer.minutes(3)}
      ]

      reaped = decide_reaps("my-app", vms)
      assert reaped == ["my-app-old"]
    end

    test "non-HTTP role: reaps once newest outlives grace even without app-ready" do
      now = System.os_time(:millisecond)

      # Ingest/build VMs never signal :app_ready. The age fallback still reaps the
      # stale duplicate once the newest has clearly outlived the swap window, so
      # orphans don't leak forever (B-204/B-336 reservation pressure).
      vms = [
        %{name: "ingest-old", state: :running, created_at: now - :timer.minutes(30)},
        %{name: "ingest-newest", state: :running, created_at: now - :timer.minutes(20)}
      ]

      reaped = decide_reaps("ingest", vms)
      assert reaped == ["ingest-old"]
    end

    test "does NOT reap when only one VM exists" do
      now = System.os_time(:millisecond)

      vms = [
        %{name: "my-app-only", state: :running, created_at: now - :timer.minutes(60)}
      ]

      # Singletons are never reaped, regardless of age.
      assert decide_reaps("my-app", vms) == []
    end

    test "B-482: reaps DEEP orphans (2+ versions behind) even while the newest is not established" do
      now = System.os_time(:millisecond)

      # The 2026-07-08 shape: a rapid multi-hop retarget left 4 versions of one
      # http-less placement running. The newest is fresh + never signals
      # :app_ready, so under the old guard EVERY older duplicate was held and
      # they piled up (8 VMs + IP collisions). Now: the immediate-previous is
      # still held (a swap may be in flight), but the two deep orphans past
      # grace are reaped so they can't accumulate.
      vms = [
        %{name: "mm-ingest-c0a4285", state: :running, created_at: now - :timer.minutes(120)},
        %{name: "mm-ingest-417d9af", state: :running, created_at: now - :timer.minutes(60)},
        %{name: "mm-ingest-ebab74d", state: :running, created_at: now - :timer.minutes(30)},
        %{name: "mm-ingest-7cc9bc", state: :running, created_at: now - :timer.minutes(2)}
      ]

      reaped = decide_reaps("mm-ingest", vms)

      assert "mm-ingest-c0a4285" in reaped
      assert "mm-ingest-417d9af" in reaped
      # immediate-previous held (newest not established); newest kept.
      refute "mm-ingest-ebab74d" in reaped
      refute "mm-ingest-7cc9bc" in reaped
    end

    test "B-482: once newest is established, immediate-previous AND deep orphans all drain" do
      now = System.os_time(:millisecond)

      vms = [
        %{name: "mm-ingest-old2", state: :running, created_at: now - :timer.minutes(120)},
        %{name: "mm-ingest-old1", state: :running, created_at: now - :timer.minutes(60)},
        # newest outlived grace (age fallback) → established even without :app_ready
        %{name: "mm-ingest-new", state: :running, created_at: now - :timer.minutes(20)}
      ]

      reaped = decide_reaps("mm-ingest", vms)

      assert "mm-ingest-old1" in reaped
      assert "mm-ingest-old2" in reaped
      refute "mm-ingest-new" in reaped
    end
  end

  describe "orphan cluster tap discovery" do
    test "filters to c-* names only" do
      # The orphan-tap sweep enumerates /sys/class/net and keeps anything
      # starting with `c-` (Fusebox's cluster-tap naming convention). The
      # filter is permissive; if a future workload uses the same prefix we
      # would need a tighter pattern. Document the current contract.
      candidates = ["lo", "eth0", "c-mark-1BGACH", "c-wiki-2X4F8", "fc-bridge", "br-my-app"]
      kept = Enum.filter(candidates, &String.starts_with?(&1, "c-"))
      assert kept == ["c-mark-1BGACH", "c-wiki-2X4F8"]
    end
  end

  # Replicates the production grouping in `Fusebox.Cleanup.group_vms_by_project/1`
  # so we can assert on it without spinning up a registry. Keep in sync with
  # the source if the regexps there change.
  defp group_vms_for_test(vms) do
    vms
    |> Enum.filter(fn %{state: state} -> state in [:running, :app_ready, :booting] end)
    |> Enum.group_by(fn %{name: name} ->
      name
      |> String.replace(~r/-v[\d][\d.-]*$/, "")
      |> String.replace(~r/-current$/, "")
      |> String.replace(~r/-[0-9a-f]{12}$/, "")
    end)
  end

  # Calls the REAL reap policy (`Fusebox.Cleanup.reap_targets/3`) so the test
  # can never drift from the source. Returns the list of VM names to stop.
  defp decide_reaps(project, vms) do
    project
    |> Fusebox.Cleanup.reap_targets(vms, System.os_time(:millisecond))
    |> Enum.map(fn {vm, _kind} -> vm.name end)
  end
end
