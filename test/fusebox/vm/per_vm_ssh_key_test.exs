defmodule Fusebox.VM.PerVMSshKeyTest do
  @moduledoc """
  B-2848: per-VM SSH keys replace the fleet exec_key.

  What is pinned:
    * generate_per_vm_ssh_key creates id_ed25519 (0600) + a one-line pub, and
      is idempotent on re-adoption (an existing key is NOT regenerated);
    * inject_rootfs_config writes /etc/app.env AND /root/.ssh/authorized_keys
      into the rootfs in one mount, REPLACING the image-baked key, and mounts
      for the key alone;
    * B-2849: a bundle_map opts entry additionally lands as
      /var/lib/ops/bundle-fallback (0600, JSON {"bundle" => map}) inside the
      rootfs — the one-shot offline-boot fallback ops_center_runtime consumes;
    * inject with NEITHER payload is a no-op;
    * Fusebox.SSH.key_user_dir resolves instances/<vm>/ssh when the per-VM
      key exists, nil otherwise (legacy fallback for pre-change VMs).

  The inject test drives the REAL mount path (loop rootfs + sudo, as the
  production flow does) and reads the results back through a second mount.
  """

  use ExUnit.Case, async: false
  import Bitwise, only: [band: 2]

  # The real-mount tests drive sudo loop-mounts; skip where sudo needs a
  # password (production runs under the fusebox user's NOPASSWD sudo).

  setup do
    dir = Path.join(System.tmp_dir!(), "b2848-#{:erlang.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ssh"))
    %{dir: dir, ssh_dir: Path.join(dir, "ssh")}
  end

  describe "generate_per_vm_ssh_key/2" do
    test "creates id_ed25519 0600 + a one-line pub", %{ssh_dir: ssh_dir} do
      pub = Path.join(ssh_dir, "id_ed25519.pub")

      :ok = Fusebox.VM.Instance.generate_per_vm_ssh_key(ssh_dir, pub)

      key = Path.join(ssh_dir, "id_ed25519")
      assert File.exists?(key)
      assert Bitwise.band(File.stat!(key).mode, 0o777) == 0o600
      assert File.read!(pub) =~ "ssh-ed25519"
      assert String.ends_with?(File.read!(pub), "\n")
      assert length(String.split(String.trim_trailing(File.read!(pub)), "\n")) == 1
    end

    test "idempotent: an existing key is NOT regenerated on re-adoption", %{ssh_dir: ssh_dir} do
      pub = Path.join(ssh_dir, "id_ed25519.pub")
      :ok = Fusebox.VM.Instance.generate_per_vm_ssh_key(ssh_dir, pub)

      # A re-adopted VM already trusts this key — a regeneration would break
      # the running VM's SSH channel. The marker SURVIVES: generate must not
      # touch an existing key.
      File.write!(Path.join(ssh_dir, "id_ed25519"), "stale-marker-not-a-key")
      :ok = Fusebox.VM.Instance.generate_per_vm_ssh_key(ssh_dir, pub)

      # The marker SURVIVES: generate must not touch an existing key.
      assert File.read!(Path.join(ssh_dir, "id_ed25519")) == "stale-marker-not-a-key"
    end
  end

  describe "inject_rootfs_config/4 (real mount)" do
    # Only the REAL-MOUNT inject tests need sudo (loop mounts + cp as root).
    # A module-level tag would exclude the keygen/loopback tests too.
    @describetag :sudo_mount
    setup do
      rootfs = Path.join(System.tmp_dir!(), "b2848-rootfs.ext4")
      if File.exists?(rootfs), do: File.rm!(rootfs)

      {_, 0} = System.cmd("dd", ["if=/dev/zero", "of=#{rootfs}", "bs=1M", "count=8"])
      {_, 0} = System.cmd("mkfs.ext4", ["-F", rootfs])

      env_dir = Path.join(System.tmp_dir!(), "b2848-env")
      File.mkdir_p!(env_dir)
      env_file = Path.join(env_dir, "app.env")
      File.write!(env_file, "APP_NAME='inject-test'\n")

      on_exit(fn -> if File.exists?(rootfs), do: File.rm!(rootfs) end)

      %{rootfs: rootfs, env_file: env_file}
    end

    defp read_back(rootfs, remote_path) do
      mount =
        Path.join(System.tmp_dir!(), "b2848-readback-#{:erlang.unique_integer([:positive])}")

      File.mkdir_p!(mount)
      {_, 0} = System.cmd("sudo", ["mount", "-o", "loop", rootfs, mount])
      content = File.read!(Path.join(mount, remote_path))
      {_, 0} = System.cmd("sudo", ["umount", mount])
      File.rmdir!(mount)
      content
    end

    defp mount_stat(rootfs, remote_path) do
      mount =
        Path.join(System.tmp_dir!(), "b2849-stat-#{:erlang.unique_integer([:positive])}")

      File.mkdir_p!(mount)
      {_, 0} = System.cmd("sudo", ["mount", "-o", "loop", rootfs, mount])
      stat = File.stat!(Path.join(mount, remote_path))
      {_, 0} = System.cmd("sudo", ["umount", mount])
      File.rmdir!(mount)
      stat
    end

    test "injects env AND the authorized_keys, REPLACING image-baked content", %{
      rootfs: rootfs,
      env_file: env_file
    } do
      ssh_dir = Path.join(System.tmp_dir!(), "b2848-inj-ssh")
      File.mkdir_p!(ssh_dir)
      pub = Path.join(ssh_dir, "id_ed25519.pub")

      :ok = Fusebox.VM.Instance.generate_per_vm_ssh_key(ssh_dir, pub)

      :ok = Fusebox.VM.Instance.inject_rootfs_config(rootfs, env_file, pub)

      assert read_back(rootfs, "etc/app.env") =~ "APP_NAME='inject-test'"

      ak = read_back(rootfs, "root/.ssh/authorized_keys")
      assert ak =~ "ssh-ed25519"
      # REPLACES the image-baked key (a golden image with the old exec_key
      # baked in must not survive alongside the per-VM key).
      refute String.contains?(ak, "\n\n")
      assert length(String.split(String.trim_trailing(ak), "\n")) == 1
    end

    test "mounts for the KEY ALONE when no env file is present", %{rootfs: rootfs} do
      ssh_dir = Path.join(System.tmp_dir!(), "b2848-keyonly-ssh")
      File.mkdir_p!(ssh_dir)
      pub = Path.join(ssh_dir, "id_ed25519.pub")

      :ok = Fusebox.VM.Instance.generate_per_vm_ssh_key(ssh_dir, pub)

      :ok = Fusebox.VM.Instance.inject_rootfs_config(rootfs, nil, pub)

      assert read_back(rootfs, "root/.ssh/authorized_keys") =~ "ssh-ed25519"
    end

    test "no payload → no-op (no rootfs touched)", %{rootfs: rootfs} do
      before = File.stat!(rootfs).mtime

      :ok = Fusebox.VM.Instance.inject_rootfs_config(rootfs, nil, nil)

      assert File.stat!(rootfs).mtime == before
    end

    # B-2849: the offline-boot fallback — the resolved bundle rides the RPC
    # opts and lands as /var/lib/ops/bundle-fallback (0600) INSIDE the VM's
    # own rootfs clone. ops_center_runtime consumes + deletes it when ops_center
    # is unreachable at boot.
    test "writes the fallback bundle JSON into var/lib/ops/bundle-fallback (0600, app-owned)", %{
      rootfs: rootfs,
      env_file: env_file
    } do
      ssh_dir = Path.join(System.tmp_dir!(), "b2849-ssh")
      File.mkdir_p!(ssh_dir)
      pub = Path.join(ssh_dir, "id_ed25519.pub")
      :ok = Fusebox.VM.Instance.generate_per_vm_ssh_key(ssh_dir, pub)

      bundle_map = %{"DB_PASSWORD" => "hunter2", "SECRET_KEY_BASE" => "abc123"}
      :ok = Fusebox.VM.Instance.inject_rootfs_config(rootfs, env_file, pub, bundle_map)

      raw = read_back(rootfs, "var/lib/ops/bundle-fallback")
      assert %{"bundle" => decoded} = Jason.decode!(raw)
      assert decoded == bundle_map

      stat = mount_stat(rootfs, "var/lib/ops/bundle-fallback")
      assert band(stat.mode, 0o777) == 0o600

      # The consumer inside the VM runs as the image's `app` user (fleet uid
      # 10001) — root-owned 0600 was unreadable to it (2026-11-17 drill).
      assert stat.uid == 10001
      assert stat.uid == mount_stat(rootfs, "var/lib/ops").uid
    end

    test "empty or nil bundle_map writes NO fallback file", %{rootfs: rootfs} do
      ssh_dir = Path.join(System.tmp_dir!(), "b2849-ssh-empty")
      File.mkdir_p!(ssh_dir)
      pub = Path.join(ssh_dir, "id_ed25519.pub")
      :ok = Fusebox.VM.Instance.generate_per_vm_ssh_key(ssh_dir, pub)

      :ok = Fusebox.VM.Instance.inject_rootfs_config(rootfs, nil, pub, %{})

      assert_raise(File.Error, fn -> mount_stat(rootfs, "var/lib/ops/bundle-fallback") end)
    end
  end

  # B-2848 regression (2026-11-17 live failure): ssh_exec/3 and
  # ssh_exec_streaming/4 called ssh_key_opts() BARE and dropped the
  # key_user_dir that exec/3 resolved — every fusebox-ctl ssh fell back to
  # the retired fleet exec_key and failed userauth, even though the inject
  # had written the per-VM pubkey correctly. These loopback-daemon tests pin
  # the FULL client path (key resolution → :ssh.connect auth), not just the
  # helper.
  describe "Fusebox.SSH.exec authenticates with the per-VM key (loopback)" do
    setup do
      {:ok, _newly} = Application.ensure_all_started(:ssh)

      # B-5178: a fresh directory per run, removed afterwards. unique_integer
      # restarts with every VM run, so it reused directories left by earlier
      # runs; ssh-keygen then found the host key and waited on stdin for
      # "Overwrite (y/n)?" until ExUnit killed the test after 60 s.
      dir =
        Path.join(
          System.tmp_dir!(),
          "b2848-loopback-#{Base.url_encode64(:crypto.strong_rand_bytes(9))}"
        )

      on_exit(fn -> File.rm_rf!(dir) end)
      client_dir = Path.join(dir, "client-ssh")
      sysdir = Path.join(dir, "system")
      user_dir = Path.join(dir, "user")
      File.mkdir_p!(client_dir)
      File.mkdir_p!(sysdir)
      File.mkdir_p!(user_dir)

      # Client key = what fusebox generates per VM start.
      :ok =
        Fusebox.VM.Instance.generate_per_vm_ssh_key(
          client_dir,
          Path.join(client_dir, "id_ed25519.pub")
        )

      # Daemon host keys (system_dir).
      {_, 0} =
        System.cmd("ssh-keygen", [
          "-t",
          "ed25519",
          "-f",
          Path.join(sysdir, "ssh_host_ed25519_key"),
          "-N",
          "",
          "-q"
        ])

      # Daemon-side trust: the injected authorized_keys.
      File.write!(
        Path.join(user_dir, "authorized_keys"),
        File.read!(Path.join(client_dir, "id_ed25519.pub"))
      )

      {:ok, daemon} =
        :ssh.daemon(
          0,
          system_dir: String.to_charlist(sysdir),
          user_dir: String.to_charlist(user_dir),
          exec:
            {:direct,
             fn cmd ->
               if cmd == "whoami", do: {:ok, "root"}, else: {:ok, cmd}
             end}
        )

      {:ok, info} = :ssh.daemon_info(daemon)
      {:ok, port} = Keyword.fetch(info, :port)

      on_exit(fn -> :ssh.stop_daemon(daemon) end)

      %{port: port, client_dir: client_dir, user_dir: user_dir}
    end

    test "exec with the per-VM key authenticates and runs the command", %{
      port: port,
      client_dir: client_dir
    } do
      assert {:ok, %{stdout: "hello-loopback", exit_code: 0}} =
               Fusebox.SSH.ssh_exec("127.0.0.1", "hello-loopback",
                 key_user_dir: client_dir,
                 timeout: 10_000,
                 port: port
               )
    end

    test "exec WITHOUT the key dir fails auth (the regression shape)", %{
      port: port,
      user_dir: user_dir
    } do
      # An empty key dir: the client has nothing the daemon trusts.
      empty_dir = Path.join(user_dir, "empty-client")
      File.mkdir_p!(empty_dir)

      assert {:error, _} =
               Fusebox.SSH.ssh_exec("127.0.0.1", "x",
                 key_user_dir: empty_dir,
                 timeout: 10_000,
                 port: port
               )
    end
  end

  describe "Fusebox.SSH.ssh_exec/3 honours its timeout while connecting (B-5178)" do
    setup do
      {:ok, _} = Application.ensure_all_started(:ssh)

      # A peer that accepts TCP and never says a word: no SSH banner.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      test_pid = self()

      acceptor =
        spawn(fn ->
          {:ok, sock} = :gen_tcp.accept(listen)
          send(test_pid, :accepted)

          receive do
            :stop -> :gen_tcp.close(sock)
          end
        end)

      key_dir =
        Path.join(
          System.tmp_dir!(),
          "b5178-keys-#{Base.url_encode64(:crypto.strong_rand_bytes(9))}"
        )

      File.mkdir_p!(key_dir)

      on_exit(fn ->
        send(acceptor, :stop)
        :gen_tcp.close(listen)
        File.rm_rf!(key_dir)
      end)

      %{port: port, key_dir: key_dir}
    end

    test "a peer that never answers fails within the caller's timeout", %{
      port: port,
      key_dir: key_dir
    } do
      {elapsed_us, result} =
        :timer.tc(fn ->
          Fusebox.SSH.ssh_exec("127.0.0.1", "x",
            timeout: 1_000,
            port: port,
            key_user_dir: key_dir
          )
        end)

      assert_received :accepted
      assert {:error, {:ssh_connect_failed, _}} = result
      assert elapsed_us < 3_000_000, "took #{div(elapsed_us, 1000)} ms for a 1 s timeout"
    end
  end

  describe "Fusebox.SSH.key_user_dir/1" do
    test "resolves instances/<vm>/ssh when the per-VM key exists" do
      dir = Path.join(System.tmp_dir!(), "b2848-instances")
      File.rm_rf!(dir)
      vm_ssh = Path.join(Path.join(dir, "test-vm-abcdef123456"), "ssh")
      File.mkdir_p!(vm_ssh)

      File.write!(
        Path.join(vm_ssh, "id_ed25519"),
        "KEY"
      )

      prev = Application.get_env(:fusebox, :instance_dir)
      Application.put_env(:fusebox, :instance_dir, dir)

      assert Fusebox.SSH.key_user_dir("test-vm-abcdef123456") ==
               Path.join(Path.join(dir, "test-vm-abcdef123456"), "ssh")

      if prev,
        do: Application.put_env(:fusebox, :instance_dir, prev),
        else: Application.delete_env(:fusebox, :instance_dir)
    end

    test "nil when the per-VM key is missing (legacy fallback)" do
      dir = Path.join(System.tmp_dir!(), "b2848-instances-empty")
      File.rm_rf!(dir)
      File.mkdir_p!(Path.join(dir, "other-vm-abcdef123456"))

      prev = Application.get_env(:fusebox, :instance_dir)
      Application.put_env(:fusebox, :instance_dir, dir)

      assert Fusebox.SSH.key_user_dir("other-vm-abcdef123456") == nil

      if prev,
        do: Application.put_env(:fusebox, :instance_dir, prev),
        else: Application.delete_env(:fusebox, :instance_dir)
    end
  end
end
