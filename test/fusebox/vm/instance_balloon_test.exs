defmodule Fusebox.VM.InstanceBalloonTest do
  @moduledoc """
  B-1186 — virtio-balloon is the only lever that shrinks a running VM.

  Firecracker fixes `mem_size_mib` at boot and has no memory hotplug, so guest
  memory is a ratchet: the host commits pages as the guest first touches them
  and never reclaims them. On host7 that left ~30 GiB idle inside two guests
  and unreachable from the host, while B-1183 was cutting ZFS ARC and
  Meilisearch's indexing budget to keep the indexer resident.

  Verified against Firecracker v1.8.0 on a scratch VM (2026-08-21): a balloon
  attached pre-boot inflates and deflates guest memory exactly as configured
  (guest free_memory 1.53 GB -> 0.99 GB on a 512 MiB inflate, back to 2.06 GB
  on deflate), and `PUT /balloon` after boot is refused with "The requested
  operation is not supported after starting the microVM."
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  describe "balloon_config/1" do
    test "nil means no balloon device at all" do
      refute Instance.balloon_config(nil)
    end

    test "deflate_on_oom is ALWAYS on — it is the guest's safety valve" do
      # Without this the guest cannot reclaim ballooned memory under its own
      # pressure, and an over-inflated balloon OOM-kills the workload instead
      # of degrading into slack. There is no caller-facing switch on purpose.
      for mib <- [0, 512, 16_384, 49_152] do
        assert %{deflate_on_oom: true} = Instance.balloon_config(mib)
      end
    end

    test "carries the requested size and enables stats polling" do
      config = Instance.balloon_config(16_384)

      assert config.amount_mib == 16_384

      # Stats are the whole point of the observability half: Firecracker's RSS
      # is a high-water mark, so a guest that freed 18 GiB is indistinguishable
      # from one still using it. Polling must be ON, not merely permitted.
      assert is_integer(config.stats_polling_interval_s)
      assert config.stats_polling_interval_s > 0
    end

    test "zero is a real balloon, not an absent one" do
      # A 0 MiB balloon still attaches the device, which is what makes a later
      # inflate possible. Conflating it with nil would silently boot VMs that
      # can never be resized — and the attach cannot be retrofitted after boot.
      assert %{amount_mib: 0} = Instance.balloon_config(0)
    end
  end

  describe "resize_balloon/2/balloon_stats/1 on an unknown VM" do
    test "report not_found rather than raising" do
      assert {:error, :not_found} = Instance.resize_balloon("no-such-vm-b1186", 128)
      assert {:error, :not_found} = Instance.balloon_stats("no-such-vm-b1186")
    end
  end
end
