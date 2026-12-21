defmodule Fusebox.PrivTest do
  use ExUnit.Case, async: true

  alias Fusebox.Priv

  @helper "/usr/local/sbin/fusebox-priv"

  describe "helper mode (default)" do
    test "every verb becomes one sudo -n call of the helper" do
      assert Priv.sudo_argvs("umount", ["/tmp/fusebox-env-x"], mode: :helper) ==
               [["-n", @helper, "umount", "/tmp/fusebox-env-x"]]

      assert Priv.sudo_argvs("install-file", ["/s", "/tmp/fusebox-env-x", "etc/a", "0600"],
               mode: :helper
             ) == [["-n", @helper, "install-file", "/s", "/tmp/fusebox-env-x", "etc/a", "0600"]]
    end

    test "the helper path is configurable" do
      assert [["-n", "/opt/h", "tap-del", "tap-a"]] =
               Priv.sudo_argvs("tap-del", ["tap-a"], mode: :helper, helper: "/opt/h")
    end

    test "unknown verbs raise instead of reaching sudo" do
      assert_raise ArgumentError, fn -> Priv.sudo_argvs("sh", ["-c", "id"], mode: :helper) end
    end

    test "B-5119: the internal DNS verbs reach the helper" do
      assert Priv.sudo_argvs("dns-add", ["app.internal", "172.20.1.5"], mode: :helper) ==
               [["-n", @helper, "dns-add", "app.internal", "172.20.1.5"]]

      assert [["-n", @helper, "dns-list"]] = Priv.sudo_argvs("dns-list", [], mode: :helper)

      assert [["-n", @helper, "dns-clear", "app.internal"]] =
               Priv.sudo_argvs("dns-clear", ["app.internal"], mode: :helper)
    end

    test "helper mode is the default" do
      assert Priv.mode() == :helper
    end
  end

  describe "direct-sudo fallback mode" do
    test "mount keeps the argv the previous sudoers rules match" do
      assert Priv.sudo_argvs("mount", ["/img", "/tmp/fusebox-env-x"], mode: :direct) ==
               [
                 [
                   "mount",
                   "-t",
                   "ext4",
                   "-o",
                   "loop,nosymfollow,nosuid,nodev",
                   "/img",
                   "/tmp/fusebox-env-x"
                 ]
               ]

      assert Priv.sudo_argvs("mount", ["/dev/zvol/t/a", "/tmp/fusebox-env-x"], mode: :direct) ==
               [
                 [
                   "mount",
                   "-t",
                   "ext4",
                   "-o",
                   "nosymfollow,nosuid,nodev",
                   "/dev/zvol/t/a",
                   "/tmp/fusebox-env-x"
                 ]
               ]

      assert Priv.sudo_argvs("mount", ["/img", "/tmp/fusebox-mount-x"], mode: :direct) ==
               [["mount", "-t", "ext4", "-o", "loop", "/img", "/tmp/fusebox-mount-x"]]

      assert Priv.sudo_argvs("mount", ["/img", "/tmp/fusebox-verify-x", "ro"], mode: :direct) ==
               [["mount", "-t", "ext4", "-o", "loop,ro", "/img", "/tmp/fusebox-verify-x"]]
    end

    test "native in-mount writes expand to the old cp/chmod/chown sequence" do
      assert Priv.sudo_argvs(
               "install-file",
               ["/s", "/tmp/fusebox-env-x", "var/lib/ops/f", "0600", "100:101"],
               mode: :direct
             ) == [
               ["cp", "--remove-destination", "/s", "/tmp/fusebox-env-x/var/lib/ops/f"],
               ["chmod", "0600", "/tmp/fusebox-env-x/var/lib/ops/f"],
               ["chown", "-h", "100:101", "/tmp/fusebox-env-x/var/lib/ops/f"]
             ]

      assert Priv.sudo_argvs("mkdir-in", ["/tmp/fusebox-env-x", "root/.ssh"], mode: :direct) ==
               [["mkdir", "-p", "/tmp/fusebox-env-x/root/.ssh"]]
    end

    test "the rest map one to one" do
      assert Priv.sudo_argvs("chown-tree", ["agent", "/tmp/fusebox-mount-x"], mode: :direct) ==
               [["chown", "-R", "fusebox:fusebox", "/tmp/fusebox-mount-x"]]

      assert Priv.sudo_argvs("apk", ["/m", "add", "curl"], mode: :direct) ==
               [["chroot", "/m", "apk", "add", "--no-cache", "curl"]]

      assert Priv.sudo_argvs("apk", ["/m", "update"], mode: :direct) ==
               [["chroot", "/m", "apk", "update", "--no-cache"]]

      assert Priv.sudo_argvs("zfs-destroy", ["t/fc/a"], mode: :direct) ==
               [["zfs", "destroy", "-r", "t/fc/a"]]

      assert Priv.sudo_argvs("tap-del", ["tap-a"], mode: :direct) == [
               ["ip", "link", "del", "tap-a"]
             ]

      assert [["systemd-run", "--unit=fusebox-vm-a", "--slice=firecracker.slice", _ | rest]] =
               Priv.sudo_argvs(
                 "vm-start",
                 ["a", "--property=Type=exec", "--", "/fc", "--id", "a"],
                 mode: :direct
               )

      assert rest == ["--property=Type=exec", "/fc", "--id", "a"]
    end
  end

  describe "run/3" do
    test "runs each argv through the injected command function and stops at the first failure" do
      parent = self()

      cmd = fn "sudo", argv, _opts ->
        send(parent, {:ran, argv})
        if hd(argv) == "chmod", do: {"denied", 1}, else: {"", 0}
      end

      assert {:error, {:priv_failed, "install-file", 1, "denied"}} =
               Priv.run("install-file", ["/s", "/tmp/fusebox-env-x", "a", "0600", "1:1"],
                 mode: :direct,
                 cmd: cmd
               )

      assert_received {:ran, ["cp" | _]}
      assert_received {:ran, ["chmod" | _]}
      refute_received {:ran, ["chown" | _]}
    end

    test "cmd/3 returns the raw {output, code} of the (last) call" do
      cmd = fn "sudo", _argv, _opts -> {"out", 0} end
      assert {"out", 0} = Priv.cmd("tap-del", ["tap-a"], cmd: cmd)
    end
  end
end
