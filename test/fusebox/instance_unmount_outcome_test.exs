defmodule Fusebox.VM.InstanceUnmountOutcomeTest do
  @moduledoc """
  B-730: `ensure_unmounted/1` logged a false ERROR on ~100% of assembles.

  `Fusebox.Image` unmounts the image itself (image.ex :87/:196/:309) before
  `ensure_unmounted` runs as the backstop, so the backstop's `umount` — and
  the `umount -l` fallback — both exited 32 with "not mounted." on a healthy
  host. The code treated any `{:error, _}` as failure and logged the B-649
  leak signal for a successful operation: 515 of them in host4's journal
  since 2026-07-08 against **zero** actual leaks, making a genuine leak
  indistinguishable from background noise.

  `unmount_outcome/2` is the pure decision core; "not mounted" is now the
  idempotent success its own comment always promised.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  @not_mounted "sudo umount /tmp/fusebox-mount-61186 failed (32): umount: /tmp/fusebox-mount-61186: not mounted.\n"

  @busy "sudo umount /mnt/x failed (32): umount: /mnt/x: target is busy.\n"

  describe "unmount_outcome/2" do
    test "a first-try success is :ok — nothing more to decide" do
      assert :ok == Instance.unmount_outcome(:ok, :not_attempted)
    end

    test "the prod case: 'not mounted' is idempotent success, not the B-649 signal" do
      # Both attempts failed with "not mounted." — this fired the ERROR on
      # ~100% of assembles before B-730. No `umount -l` is even attempted.
      assert :ok == Instance.unmount_outcome({:error, @not_mounted}, :not_attempted)
    end

    test "a busy mount rescued by the lazy unmount reports :lazy, not :error" do
      busy = {:error, "sudo umount /mnt/x failed (32): umount: /mnt/x: target is busy.\n"}

      assert {:lazy, first_error} = Instance.unmount_outcome(busy, :ok)
      assert first_error == elem(busy, 1)
    end

    test "the review-blocker shape: a real first failure with no lazy attempt is total" do
      # Spec-legal but previously raised CondClauseError. ensure_unmounted/1
      # never produces this pairing, yet unmount_outcome/2 is public with
      # this spec — the contract must hold without a raise.
      denied = {:error, "sudo umount /mnt/x failed (1): permission denied.\n"}

      assert {:error, first_error, nil} = Instance.unmount_outcome(denied, :not_attempted)
      assert first_error == elem(denied, 1)
    end

    test "the mount vanishing between attempts is :ok — not a false leak signal" do
      busy = {:error, "sudo umount /mnt/x failed (32): umount: /mnt/x: target is busy.\n"}

      vanished =
        {:error, "sudo umount -l /mnt/x failed (32): umount: /mnt/x: not mounted.\n"}

      assert :ok == Instance.unmount_outcome(busy, vanished)
    end

    test "both failing for a real reason is the genuine B-649 leak signal" do
      busy = {:error, "sudo umount /mnt/x failed (32): target is busy.\n"}
      lazy = {:error, "sudo umount -l /mnt/x failed (1): no such file or directory.\n"}

      assert {:error, first_error, lazy_error} = Instance.unmount_outcome(busy, lazy)
      assert first_error == elem(busy, 1)
      assert lazy_error == elem(lazy, 1)
    end
  end

  describe "not_mounted?/1" do
    test "matches the util-linux 'not mounted.' wording (exit 32)" do
      assert Instance.not_mounted?(@not_mounted)
    end

    test "does not match real failures" do
      refute Instance.not_mounted?("sudo umount /mnt/x failed (32): target is busy.\n")
      refute Instance.not_mounted?("sudo umount /mnt/x failed (1): permission denied.\n")
    end

    test "requires the rc marker AND the wording — busy exits 32 too" do
      # util-linux uses exit 32 for "target is busy" as well, so "(32)" alone
      # must never classify a genuine leak as idempotent success.
      refute Instance.not_mounted?(@busy)
    end

    test "wording without the rc marker does not match" do
      # sudo/2 always bakes "(<rc>)" into the reason, so in production this
      # shape never reaches not_mounted? — the anchor is deliberately strict.
      refute Instance.not_mounted?("umount: /tmp/fusebox-mount-x: not mounted.\n")
    end

    test "a non-binary reason (any future sudo shape) is never 'not mounted'" do
      refute Instance.not_mounted?(:timeout)
      refute Instance.not_mounted?(nil)
    end
  end
end
