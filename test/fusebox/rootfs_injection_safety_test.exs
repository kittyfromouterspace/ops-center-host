defmodule Fusebox.RootfsInjectionSafetyTest do
  @moduledoc """
  A persistent VM's root filesystem is reused across starts, so its contents
  are controlled by whatever ran inside the guest. The host mounts it and
  writes the env file, authorized_keys and the fallback bundle as root before
  boot. Absolute symlinks inside the guest filesystem would resolve against
  the HOST, so the mount must refuse to follow symlinks and every target path
  is checked for symlinked components before any write.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  describe "injection_mount_args/2" do
    test "a file-backed rootfs mounts loop with nosymfollow,nosuid,nodev" do
      args = Instance.injection_mount_args("/var/lib/fc/vm/rootfs.ext4", "/tmp/m")
      assert ["-t", "ext4", "-o", opts, "/var/lib/fc/vm/rootfs.ext4", "/tmp/m"] = args

      assert opts |> String.split(",") |> Enum.sort() == [
               "loop",
               "nodev",
               "nosuid",
               "nosymfollow"
             ]
    end

    test "a block-device rootfs mounts with the same protections, no loop" do
      args = Instance.injection_mount_args("/dev/zvol/pool/vm", "/tmp/m")
      assert ["-t", "ext4", "-o", opts, "/dev/zvol/pool/vm", "/tmp/m"] = args
      assert opts |> String.split(",") |> Enum.sort() == ["nodev", "nosuid", "nosymfollow"]
    end
  end

  describe "refuse_symlinked_path/2" do
    setup do
      root = Path.join(System.tmp_dir!(), "rootfs-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      %{root: root}
    end

    test "ok for a plain directory tree, existing or not", %{root: root} do
      File.mkdir_p!(Path.join(root, "etc"))
      assert :ok = Instance.refuse_symlinked_path(root, "etc/app.env")
      assert :ok = Instance.refuse_symlinked_path(root, "var/lib/ops/bundle-fallback")
    end

    test "refuses a symlinked intermediate directory", %{root: root} do
      File.ln_s!("/etc/cron.d", Path.join(root, "etc"))

      assert {:error, {:symlink_in_path, path}} =
               Instance.refuse_symlinked_path(root, "etc/app.env")

      assert path == Path.join(root, "etc")
    end

    test "refuses a symlinked final component", %{root: root} do
      File.mkdir_p!(Path.join(root, "root/.ssh"))
      File.ln_s!("/root/.ssh/authorized_keys", Path.join(root, "root/.ssh/authorized_keys"))

      assert {:error, {:symlink_in_path, _}} =
               Instance.refuse_symlinked_path(root, "root/.ssh/authorized_keys")
    end

    test "refuses a relative path that climbs out of the root", %{root: root} do
      assert {:error, {:unsafe_path, _}} = Instance.refuse_symlinked_path(root, "../etc/passwd")
    end
  end

  describe "release env.sh hooks" do
    setup do
      mnt = Path.join(System.tmp_dir!(), "img-#{System.unique_integer([:positive])}")
      rel = Path.join(mnt, "opt/app/releases/1.0.0")
      File.mkdir_p!(rel)
      on_exit(fn -> File.rm_rf!(mnt) end)
      %{mnt: mnt, rel: rel}
    end

    test "a symlinked env.sh is never written through", %{mnt: mnt, rel: rel} do
      target = Path.join(mnt, "elsewhere.sh")
      File.write!(target, "# original\n")
      File.ln_s!(target, Path.join(rel, "env.sh"))

      assert Fusebox.Image.release_env_sh(mnt) == nil
      assert File.read!(target) == "# original\n"
    end

    test "a regular env.sh is found", %{mnt: mnt, rel: rel} do
      File.write!(Path.join(rel, "env.sh"), "#!/bin/sh\n")
      assert Fusebox.Image.release_env_sh(mnt) == Path.join(rel, "env.sh")
    end
  end

  describe "tenant tarball extraction" do
    # B-5165: the image bake unpacks with Fusebox.SafeTar (see safe_tar_test.exs).
    test "SafeTar refuses a symlink that leaves the extraction directory" do
      dir = Path.join(System.tmp_dir!(), "tar-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "out"))
      on_exit(fn -> File.rm_rf!(dir) end)

      tarball = Path.join(dir, "evil.tar.gz")
      link = Path.join(dir, "app-link")
      File.ln_s!("/etc", link)

      :ok =
        :erl_tar.create(
          String.to_charlist(tarball),
          [{~c"app/env.sh", String.to_charlist(link)}],
          [:compressed]
        )

      assert {:error, {"app/env.sh -> /etc", :unsafe_symlink}} =
               Fusebox.SafeTar.extract(tarball, Path.join(dir, "out"))

      refute File.exists?(Path.join(dir, "out/app/env.sh"))
    end
  end
end
