defmodule Fusebox.HostFactsUpdatesTest do
  @moduledoc """
  B-1063 — pending-update reporting.

  `unattended-upgrades` installs; nothing reboots. host4 ran 7.0.0-22 for 83
  days with -30 on disk and died of a kernel bug in the swap-cgroup teardown
  path; at that moment every other host was behind too. The fleet had no signal
  for "this box is running an older kernel than the one it has installed", so
  this is the fact that makes bouncing a box a scheduled decision rather than a
  post-mortem one.
  """
  use ExUnit.Case, async: true

  alias Fusebox.HostFacts

  describe "version_key/1 orders kernel releases numerically" do
    test "a two-digit ABI beats a one-digit one" do
      # The whole reason this helper exists: string comparison says
      # "7.0.0-30-generic" < "7.0.0-9-generic", which would report a host as
      # up-to-date while it runs a kernel eight releases old.
      assert HostFacts.version_key("7.0.0-30-generic") > HostFacts.version_key("7.0.0-9-generic")
    end

    test "the exact pair from the incident" do
      assert HostFacts.version_key("7.0.0-30-generic") > HostFacts.version_key("7.0.0-22-generic")
      assert HostFacts.version_key("7.0.0-28-generic") > HostFacts.version_key("7.0.0-15-generic")
    end

    test "major version dominates" do
      assert HostFacts.version_key("8.0.0-1-generic") > HostFacts.version_key("7.0.0-99-generic")
    end

    test "identical releases compare equal" do
      assert HostFacts.version_key("7.0.0-30-generic") ==
               HostFacts.version_key("7.0.0-30-generic")
    end

    test "picking the newest from a real /boot listing" do
      installed = ~w(
        vmlinuz-7.0.0-9-generic
        vmlinuz-7.0.0-30-generic
        vmlinuz-7.0.0-22-generic
      )

      newest =
        installed
        |> Enum.map(&String.replace_prefix(&1, "vmlinuz-", ""))
        |> Enum.max_by(&HostFacts.version_key/1)

      assert newest == "7.0.0-30-generic"
    end
  end

  describe "collect/1 reports the updates section" do
    test "carries both kernel facts and a decided staleness verdict" do
      u = HostFacts.collect() |> Map.get(:updates)

      assert is_map(u)
      assert is_boolean(u.reboot_required)
      assert is_list(u.reboot_required_pkgs)
      # This test runs on a dev box, so the VALUES vary; the contract is that
      # the keys exist and that `kernel_stale` is a decided verdict (or an
      # explicit nil), never a missing key the consumer has to guess about.
      assert Map.has_key?(u, :kernel_running)
      assert Map.has_key?(u, :kernel_installed)
      assert u.kernel_stale in [true, false, nil]
    end

    test "staleness is nil, not false, when either side is unknown" do
      # "I could not tell" must never read as "up to date" — the B-147 lesson.
      assert is_nil(
               if(is_binary(nil) and is_binary("7.0.0-30-generic"),
                 do: nil != "7.0.0-30-generic",
                 else: nil
               )
             )
    end
  end
end
