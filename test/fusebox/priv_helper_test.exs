defmodule Fusebox.PrivHelperTest do
  @moduledoc """
  The root-owned privileged helper (`priv/bin/fusebox-priv`) is the only
  thing the agent account may run through sudo for the operations it covers,
  so its argument validation is the privilege boundary. These tests drive the
  real program: `--dry-run` for the exec subcommands (it prints the argv it
  would run and executes nothing), and real runs for the native in-mount
  writes, which are safe as a non-root user.
  """
  use ExUnit.Case, async: true

  @helper Path.expand("../../priv/bin/fusebox-priv", __DIR__)

  @moduletag skip: is_nil(System.find_executable("python3")) && "python3 not installed"

  setup do
    base = Path.join(System.tmp_dir!(), "priv-helper-#{System.unique_integer([:positive])}")
    data_root = Path.join(base, "data")
    scratch = Path.join(base, "scratch")
    File.mkdir_p!(Path.join(data_root, "images"))
    File.mkdir_p!(Path.join(data_root, "instances/vm-a"))
    File.mkdir_p!(scratch)
    image = Path.join(data_root, "images/app.ext4")
    File.write!(image, "img")
    mnt = Path.join(scratch, "fusebox-env-abc")
    File.mkdir_p!(mnt)
    asm = Path.join(scratch, "fusebox-mount-abc")
    File.mkdir_p!(asm)

    config = %{
      "data_root" => data_root,
      "scratch_roots" => [scratch],
      "zfs_prefixes" => ["tank/fc", "tank/search"],
      "firecracker_bin" => "/usr/bin/firecracker",
      "vmm_user" => "firecracker",
      "vmm_group" => "fusebox",
      "require_mounted" => false,
      "dns_subnets" => ["172.20.1.0/24", "172.20.2.0/24"]
    }

    cfg_path = Path.join(base, "priv.json")
    File.write!(cfg_path, Jason.encode!(config))
    on_exit(fn -> File.rm_rf!(base) end)

    %{
      base: base,
      cfg: cfg_path,
      config: config,
      data_root: data_root,
      scratch: scratch,
      image: image,
      mnt: mnt,
      asm: asm
    }
  end

  defp run(ctx, args, opts \\ []) do
    flags = if Keyword.get(opts, :dry, true), do: ["--dry-run"], else: []
    cfg = Keyword.get(opts, :cfg, ctx.cfg)

    {out, code} =
      System.cmd("python3", [@helper, "--config", cfg | flags] ++ args, stderr_to_stdout: true)

    {code, out}
  end

  defp argv!(ctx, args) do
    {code, out} = run(ctx, args)
    assert code == 0, "expected success for #{inspect(args)}, got #{code}: #{out}"
    Jason.decode!(out)["argv"]
  end

  defp rejected!(ctx, args, opts \\ []) do
    {code, out} = run(ctx, args, opts)
    assert code == 64, "expected rejection for #{inspect(args)}, got #{code}: #{out}"
    out
  end

  describe "argv framing" do
    test "no subcommand and unknown subcommands are rejected", ctx do
      rejected!(ctx, [])
      rejected!(ctx, ["shell"])
      rejected!(ctx, ["sh", "-c", "id"])
      rejected!(ctx, ["--help-me"])
    end

    test "--config is ignored-for-safety: it is refused for a real run as root" do
      # Not testable as root here; the source asserts geteuid() != 0 or
      # --dry-run before a --config path is honoured. Guard the contract text.
      src = File.read!(@helper)
      assert src =~ "geteuid() != 0"
    end

    test "wrong arity is rejected", ctx do
      rejected!(ctx, ["umount"])
      rejected!(ctx, ["umount", ctx.mnt, "extra"])
      rejected!(ctx, ["tap-del"])
    end
  end

  describe "mount / umount" do
    test "a data-root image onto an injection mount point gets the fixed hardened options",
         ctx do
      assert argv!(ctx, ["mount", ctx.image, ctx.mnt]) ==
               ["mount", "-t", "ext4", "-o", "loop,nosymfollow,nosuid,nodev", ctx.image, ctx.mnt]
    end

    test "assembly mount points get nosuid; ro is honoured", ctx do
      assert argv!(ctx, ["mount", ctx.image, ctx.asm]) ==
               ["mount", "-t", "ext4", "-o", "loop,nosuid", ctx.image, ctx.asm]

      assert argv!(ctx, ["mount", ctx.image, ctx.asm, "ro"]) ==
               ["mount", "-t", "ext4", "-o", "loop,nosuid,ro", ctx.image, ctx.asm]

      rejected!(ctx, ["mount", ctx.image, ctx.asm, "rw,suid"])
    end

    test "mount points outside the scratch prefixes or with traversal are rejected", ctx do
      rejected!(ctx, ["mount", ctx.image, "/etc"])
      rejected!(ctx, ["mount", ctx.image, Path.join(ctx.scratch, "other-abc")])
      rejected!(ctx, ["mount", ctx.image, ctx.mnt <> "/../../etc"])
      rejected!(ctx, ["mount", ctx.image, "-oremount"])
    end

    test "a symlinked mount point is rejected", ctx do
      link = Path.join(ctx.scratch, "fusebox-env-link")
      File.ln_s!("/etc", link)
      rejected!(ctx, ["mount", ctx.image, link])
    end

    test "sources must be regular files in the data root or owned by the caller", ctx do
      rejected!(ctx, ["mount", "/etc/passwd", ctx.mnt])
      rejected!(ctx, ["mount", "/dev/null", ctx.mnt])
      rejected!(ctx, ["mount", "/dev/zvol/other/x", ctx.mnt])

      link = Path.join(ctx.data_root, "images/link.ext4")
      File.ln_s!("/etc/passwd", link)
      rejected!(ctx, ["mount", link, ctx.mnt])
    end

    test "umount and lazy umount accept only scratch mount points", ctx do
      assert argv!(ctx, ["umount", ctx.mnt]) == ["umount", ctx.mnt]
      assert argv!(ctx, ["umount-lazy", ctx.mnt]) == ["umount", "-l", ctx.mnt]
      rejected!(ctx, ["umount", "/"])
      rejected!(ctx, ["umount", ctx.mnt <> "/.."])
    end
  end

  describe "chown" do
    test "chown-tree hands a mount point to the agent or back to root", ctx do
      uid = :os.cmd(~c"id -u") |> to_string() |> String.trim()
      gid = :os.cmd(~c"id -g") |> to_string() |> String.trim()

      assert argv!(ctx, ["chown-tree", "agent", ctx.asm]) ==
               ["chown", "-R", "-P", "#{uid}:#{gid}", ctx.asm]

      assert argv!(ctx, ["chown-tree", "root", ctx.asm]) ==
               ["chown", "-R", "-P", "0:0", ctx.asm]

      rejected!(ctx, ["chown-tree", "1000:1000", ctx.asm])
      rejected!(ctx, ["chown-tree", "root", "/etc"])
    end

    test "chown-path stays inside the data root and never grants root", ctx do
      user = :os.cmd(~c"id -un") |> to_string() |> String.trim()
      group = :os.cmd(~c"id -gn") |> to_string() |> String.trim()
      dir = Path.join(ctx.data_root, "instances/vm-a")

      assert ["chown", "-R", "-P", _, ^dir] = argv!(ctx, ["chown-path", "#{user}:#{group}", dir])

      rejected!(ctx, ["chown-path", "#{user}:#{group}", "/etc"])
      rejected!(ctx, ["chown-path", "#{user}:#{group}", ctx.data_root])
      rejected!(ctx, ["chown-path", "#{user}:#{group}", dir <> "/../../.."])
      rejected!(ctx, ["chown-path", "root:root", dir])
      rejected!(ctx, ["chown-path", "#{user}:#{group};id", dir])
    end
  end

  describe "native in-mount writes (real run, non-root)" do
    test "mkdir-in, install-file and chown-in write inside the mount point", ctx do
      uid = :os.cmd(~c"id -u") |> to_string() |> String.trim()
      gid = :os.cmd(~c"id -g") |> to_string() |> String.trim()
      src = Path.join(ctx.base, "app.env")
      File.write!(src, "A=1\n")

      assert {0, _} = run(ctx, ["mkdir-in", ctx.mnt, "root/.ssh"], dry: false)
      assert File.dir?(Path.join(ctx.mnt, "root/.ssh"))

      assert {0, _} =
               run(ctx, ["install-file", src, ctx.mnt, "root/.ssh/authorized_keys", "0600"],
                 dry: false
               )

      target = Path.join(ctx.mnt, "root/.ssh/authorized_keys")
      assert File.read!(target) == "A=1\n"
      assert File.stat!(target).mode |> Bitwise.band(0o777) == 0o600

      assert {0, _} =
               run(ctx, ["chown-in", ctx.mnt, "root/.ssh/authorized_keys", "#{uid}:#{gid}"],
                 dry: false
               )
    end

    test "install-file replaces an existing regular file", ctx do
      src = Path.join(ctx.base, "new.env")
      File.write!(src, "NEW=1\n")
      File.mkdir_p!(Path.join(ctx.mnt, "etc"))
      File.write!(Path.join(ctx.mnt, "etc/app.env"), "OLD=1\n")

      assert {0, _} = run(ctx, ["install-file", src, ctx.mnt, "etc/app.env", "0600"], dry: false)
      assert File.read!(Path.join(ctx.mnt, "etc/app.env")) == "NEW=1\n"
    end

    test "a symlinked parent component is refused, nothing is written outside", ctx do
      outside = Path.join(ctx.base, "outside")
      File.mkdir_p!(outside)
      File.ln_s!(outside, Path.join(ctx.mnt, "etc"))
      src = Path.join(ctx.base, "x.env")
      File.write!(src, "X=1\n")

      rejected!(ctx, ["install-file", src, ctx.mnt, "etc/app.env", "0600"], dry: false)
      refute File.exists?(Path.join(outside, "app.env"))
      rejected!(ctx, ["mkdir-in", ctx.mnt, "etc/sub"], dry: false)
      refute File.exists?(Path.join(outside, "sub"))
    end

    test "a symlinked final target is refused", ctx do
      File.mkdir_p!(Path.join(ctx.mnt, "etc"))
      File.ln_s!("/etc/passwd", Path.join(ctx.mnt, "etc/app.env"))
      src = Path.join(ctx.base, "x.env")
      File.write!(src, "X=1\n")

      rejected!(ctx, ["install-file", src, ctx.mnt, "etc/app.env", "0600"], dry: false)
      rejected!(ctx, ["chown-in", ctx.mnt, "etc/app.env", "0:0"], dry: false)
    end

    test "traversal, absolute paths and bad modes are refused", ctx do
      src = Path.join(ctx.base, "x.env")
      File.write!(src, "X=1\n")

      for rel <- ["../escape", "etc/../../escape", "/etc/passwd", "", "etc//x", "./etc"] do
        rejected!(ctx, ["install-file", src, ctx.mnt, rel, "0600"], dry: false)
      end

      rejected!(ctx, ["install-file", src, ctx.mnt, "etc/x", "4755"], dry: false)
      rejected!(ctx, ["install-file", "/etc/shadow", ctx.mnt, "etc/x", "0600"], dry: false)
      rejected!(ctx, ["chown-in", ctx.mnt, "etc", "0:0;id"], dry: false)
    end
  end

  describe "apk in the assembly chroot" do
    test "fixed apk shapes with validated package names", ctx do
      assert argv!(ctx, ["apk", ctx.asm, "info", "-e", "curl"]) ==
               ["chroot", ctx.asm, "apk", "info", "-e", "curl"]

      assert argv!(ctx, ["apk", ctx.asm, "info", "so:libssl.so.3"]) ==
               ["chroot", ctx.asm, "apk", "info", "so:libssl.so.3"]

      assert argv!(ctx, ["apk", ctx.asm, "update"]) ==
               ["chroot", ctx.asm, "apk", "update", "--no-cache"]

      assert argv!(ctx, ["apk", ctx.asm, "add", "curl", "jq"]) ==
               ["chroot", ctx.asm, "apk", "add", "--no-cache", "curl", "jq"]
    end

    test "injection and foreign roots are rejected", ctx do
      rejected!(ctx, ["apk", ctx.asm, "add", "curl;id"])
      rejected!(ctx, ["apk", ctx.asm, "add", "--allow-untrusted", "x"])
      rejected!(ctx, ["apk", ctx.asm, "add", "-X", "http://evil"])
      rejected!(ctx, ["apk", ctx.asm, "del", "curl"])
      rejected!(ctx, ["apk", ctx.asm, "add"])
      rejected!(ctx, ["apk", "/", "add", "curl"])
      # Only assembly mount points, never a guest injection mount.
      rejected!(ctx, ["apk", ctx.mnt, "add", "curl"])
    end
  end

  describe "zfs and dd" do
    test "dataset operations stay under the configured prefixes", ctx do
      assert argv!(ctx, ["zfs-clone", "tank/fc/golden/abc@base", "tank/fc/vm/vm-a"]) ==
               ["zfs", "clone", "tank/fc/golden/abc@base", "tank/fc/vm/vm-a"]

      assert argv!(ctx, ["zfs-snapshot", "tank/fc/golden/abc@base"]) ==
               ["zfs", "snapshot", "tank/fc/golden/abc@base"]

      assert argv!(ctx, ["zfs-destroy", "tank/fc/vm/vm-a"]) ==
               ["zfs", "destroy", "-r", "tank/fc/vm/vm-a"]

      assert argv!(ctx, ["zfs-create-zvol", "1073741824", "tank/fc/golden/abc"]) ==
               [
                 "zfs",
                 "create",
                 "-V",
                 "1073741824",
                 "-o",
                 "volblocksize=16K",
                 "tank/fc/golden/abc"
               ]

      assert argv!(ctx, ["zfs-send-estimate", "tank/search/idx@b", "tank/search/idx@a"]) ==
               ["zfs", "send", "-nP", "-i", "tank/search/idx@a", "tank/search/idx@b"]
    end

    test "prefix escapes, prefix roots and option injection are rejected", ctx do
      rejected!(ctx, ["zfs-destroy", "tank/fc"])
      rejected!(ctx, ["zfs-destroy", "tank"])
      rejected!(ctx, ["zfs-destroy", "tank/fcx/vm"])
      rejected!(ctx, ["zfs-destroy", "rpool/ROOT/ubuntu"])
      rejected!(ctx, ["zfs-destroy", "tank/fc/../ROOT"])
      rejected!(ctx, ["zfs-destroy", "-R"])
      rejected!(ctx, ["zfs-clone", "tank/fc/golden/abc@base", "rpool/x"])
      rejected!(ctx, ["zfs-snapshot", "tank/fc/golden/abc"])
      rejected!(ctx, ["zfs-create-zvol", "1G;id", "tank/fc/golden/abc"])
    end

    test "dd writes only to zvols under the prefixes", ctx do
      rejected!(ctx, ["dd-zvol", ctx.image, "/dev/sda"])
      rejected!(ctx, ["dd-zvol", ctx.image, "/dev/zvol/rpool/swap"])
      rejected!(ctx, ["dd-zvol", "/etc/shadow", "/dev/zvol/tank/fc/golden/abc"])
    end
  end

  describe "vm-start" do
    defp vm_props(ctx) do
      rw = Path.join(ctx.data_root, "instances/vm-a")

      [
        "--property=Type=exec",
        "--property=KillSignal=SIGTERM",
        "--property=TimeoutStopSec=30",
        "--property=Restart=no",
        "--property=MemoryHigh=1152M",
        "--property=MemoryMax=1280M",
        "--property=User=firecracker",
        "--property=Group=fusebox",
        "--property=UMask=0007",
        "--property=CapabilityBoundingSet=",
        "--property=NoNewPrivileges=yes",
        "--property=ProtectSystem=strict",
        "--property=ReadWritePaths=#{rw}",
        "--property=DeviceAllow=/dev/kvm rw"
      ]
    end

    test "a conforming spec runs the pinned VMM under a fixed unit and slice", ctx do
      sock = Path.join(ctx.data_root, "instances/vm-a/firecracker.sock")

      argv =
        argv!(
          ctx,
          ["vm-start", "vm-a"] ++
            vm_props(ctx) ++ ["--", "/usr/bin/firecracker", "--api-sock", sock, "--id", "vm-a"]
        )

      assert [
               "systemd-run",
               "--unit=fusebox-vm-vm-a",
               "--slice=firecracker.slice",
               "--description=Firecracker VM: vm-a" | rest
             ] = argv

      assert Enum.take(rest, -5) == ["/usr/bin/firecracker", "--api-sock", sock, "--id", "vm-a"]
    end

    test "a non-conforming spec is rejected", ctx do
      sock = Path.join(ctx.data_root, "instances/vm-a/firecracker.sock")
      fc = ["--", "/usr/bin/firecracker", "--api-sock", sock]
      props = vm_props(ctx)

      rejected!(ctx, ["vm-start", "vm-a", "--property=ExecStartPre=/bin/sh -c id" | fc])
      rejected!(ctx, ["vm-start", "vm-a", "--property=User=root" | fc])
      rejected!(ctx, ["vm-start", "vm-a", "--property=ReadWritePaths=/" | fc])
      rejected!(ctx, ["vm-start", "vm-a", "--property=CapabilityBoundingSet=CAP_SYS_ADMIN" | fc])
      rejected!(ctx, ["vm-start", "vm-a", "--uid=0" | fc])
      rejected!(ctx, ["vm-start", "../x" | props ++ fc])
      rejected!(ctx, ["vm-start", "vm-a" | props ++ ["--", "/bin/sh", "-c", "id"]])
      rejected!(ctx, ["vm-start", "vm-a" | props ++ fc ++ ["--no-seccomp"]])

      rejected!(ctx, [
        "vm-start",
        "vm-a" | props ++ ["--", "/usr/bin/firecracker", "--api-sock", "/etc/x"]
      ])

      rejected!(ctx, ["vm-start", "vm-a" | props])
    end

    test "the agent's real property sets (all sandbox modes) are accepted", ctx do
      rw = Path.join(ctx.data_root, "instances/vm-a")
      sock = Path.join(rw, "firecracker.sock")

      base = [
        "--property=Type=exec",
        "--property=KillSignal=SIGTERM",
        "--property=TimeoutStopSec=30",
        "--property=Restart=no"
      ]

      memory = Fusebox.Systemd.Run.cgroup_memory_properties(1024)
      vmm = ["--", "/usr/bin/firecracker", "--api-sock", sock, "--id", "vm-a"]

      for sandbox <- [
            ["--property=UMask=0000"],
            Fusebox.Systemd.Run.sandbox_properties([rw], false),
            Fusebox.Systemd.Run.sandbox_properties([rw], true)
          ] do
        assert [_ | _] = argv!(ctx, ["vm-start", "vm-a"] ++ base ++ memory ++ sandbox ++ vmm)
      end
    end

    test "vm_require_nonroot refuses a VMM without the dedicated user", ctx do
      cfg = Path.join(ctx.base, "nonroot.json")
      File.write!(cfg, Jason.encode!(Map.put(ctx.config, "vm_require_nonroot", true)))
      sock = Path.join(ctx.data_root, "instances/vm-a/firecracker.sock")

      rejected!(
        ctx,
        [
          "vm-start",
          "vm-a",
          "--property=Type=exec",
          "--",
          "/usr/bin/firecracker",
          "--api-sock",
          sock
        ],
        cfg: cfg
      )
    end
  end

  describe "network devices" do
    test "tap and bridge verbs build fixed argv", ctx do
      assert argv!(ctx, ["tap-add", "tap-vm-a"]) ==
               ["ip", "tuntap", "add", "dev", "tap-vm-a", "mode", "tap"]

      assert argv!(ctx, ["tap-add", "tap-vm-a", "firecracker"]) ==
               ["ip", "tuntap", "add", "dev", "tap-vm-a", "mode", "tap", "user", "firecracker"]

      assert argv!(ctx, ["tap-del", "cl-vm-a"]) == ["ip", "link", "del", "cl-vm-a"]
      assert argv!(ctx, ["link-up", "tap-vm-a"]) == ["ip", "link", "set", "tap-vm-a", "up"]

      assert argv!(ctx, ["link-master", "tap-vm-a", "fc-bridge"]) ==
               ["ip", "link", "set", "tap-vm-a", "master", "fc-bridge"]

      assert argv!(ctx, ["link-mtu", "cl-vm-a", "1450"]) ==
               ["ip", "link", "set", "cl-vm-a", "mtu", "1450"]

      assert argv!(ctx, ["bridge-isolate", "cl-vm-a"]) ==
               ["bridge", "link", "set", "dev", "cl-vm-a", "learning", "off", "flood", "off"]

      assert argv!(ctx, ["fdb-replace", "02:fc:00:00:00:01", "cl-vm-a"]) ==
               [
                 "bridge",
                 "fdb",
                 "replace",
                 "02:fc:00:00:00:01",
                 "dev",
                 "cl-vm-a",
                 "master",
                 "static"
               ]
    end

    # Fusebox.VM.Instance.tap_name/1 and cluster_tap_name/1 hash a long VM
    # name to "t-<4>-<6>" / "c-<4>-<6>" with Integer.to_string(36), which
    # emits UPPERCASE letters. A control-plane VM is always long
    # ("ops-center-<12 hex>"), so the helper must accept exactly these names.
    test "the agent's hashed tap names for long VM names are accepted", ctx do
      assert argv!(ctx, ["tap-add", "t-ops--1BD4HB", "firecracker"]) ==
               [
                 "ip",
                 "tuntap",
                 "add",
                 "dev",
                 "t-ops--1BD4HB",
                 "mode",
                 "tap",
                 "user",
                 "firecracker"
               ]

      assert argv!(ctx, ["tap-add", "c-ops--1BD4HB"]) ==
               ["ip", "tuntap", "add", "dev", "c-ops--1BD4HB", "mode", "tap"]

      assert argv!(ctx, ["link-master", "c-ops--1BD4HB", "br-ops-center"]) ==
               ["ip", "link", "set", "c-ops--1BD4HB", "master", "br-ops-center"]

      for vm <- ["ops-center-0123456789ab", "build-agent-0123456789ab", "pool-base-1234567"],
          prefix <- ["t-", "c-"] do
        hash = vm |> :erlang.phash2() |> Integer.to_string(36) |> String.slice(0, 6)
        name = "#{prefix}#{String.slice(vm, 0, 4)}-#{hash}"
        assert argv!(ctx, ["link-up", name]) == ["ip", "link", "set", name, "up"]
      end
    end

    test "only agent-owned tap names may be touched", ctx do
      rejected!(ctx, ["tap-del", "c-"])
      rejected!(ctx, ["tap-del", "C-OPS--1BD4HB"])
      rejected!(ctx, ["tap-del", "t-ops--1BD4HB0000"])
      rejected!(ctx, ["tap-del", "eth0"])
      rejected!(ctx, ["tap-del", "wg0"])
      rejected!(ctx, ["tap-del", "fc-bridge"])
      rejected!(ctx, ["link-master", "eth0", "fc-bridge"])
      rejected!(ctx, ["tap-add", "tap-vm-a", "root"])
      rejected!(ctx, ["link-mtu", "cl-vm-a", "99999"])
      rejected!(ctx, ["fdb-replace", "zz", "cl-vm-a"])
      rejected!(ctx, ["link-master", "tap-vm-a", "fc-bridge type vxlan"])
    end
  end

  # B-5119: the agent keeps <project>.internal pointed at running VMs through
  # unbound's control socket. The helper is what keeps that from becoming a
  # way to point any name anywhere.
  describe "internal DNS" do
    @ctl ["unbound-control", "-s", "/run/unbound.ctl"]

    test "list, add and clear run one fixed unbound-control call", ctx do
      assert argv!(ctx, ["dns-list"]) == @ctl ++ ["list_local_data"]

      assert argv!(ctx, ["dns-add", "ops-center-agent.internal", "172.20.2.44"]) ==
               @ctl ++ ["local_data", "ops-center-agent.internal. 30 IN A 172.20.2.44"]

      assert argv!(ctx, ["dns-clear", "ops-center-agent.internal"]) ==
               @ctl ++ ["local_data_remove", "ops-center-agent.internal"]
    end

    test "the control socket comes from the root-owned config", ctx do
      cfg = Path.join(ctx.base, "dns.json")
      File.write!(cfg, Jason.encode!(Map.put(ctx.config, "unbound_control_socket", "/run/u.ctl")))
      {0, out} = run(ctx, ["dns-list"], cfg: cfg)
      assert ["unbound-control", "-s", "/run/u.ctl" | _] = Jason.decode!(out)["argv"]
    end

    test "only single-label .internal names", ctx do
      for name <- [
            "example.com",
            "ops-center.example.com",
            "a.b.internal",
            "internal",
            ".internal",
            "-x.internal",
            "x-.internal",
            "Upper.internal",
            "under_score.internal",
            "x.internal.",
            "x.internal\n",
            "x.internal extra",
            "x.internal 30 IN A 172.20.1.4",
            String.duplicate("a", 64) <> ".internal"
          ] do
        rejected!(ctx, ["dns-add", name, "172.20.1.5"])
        rejected!(ctx, ["dns-clear", name])
      end
    end

    test "only addresses inside the configured VM subnets", ctx do
      for ip <- ["10.0.0.1", "172.20.3.5", "192.0.2.1", "172.20.1", "172.20.1.256", "::1", "x"] do
        rejected!(ctx, ["dns-add", "app.internal", ip])
      end
    end

    test "no subnets configured: every add is refused", ctx do
      cfg = Path.join(ctx.base, "nodns.json")
      File.write!(cfg, Jason.encode!(Map.delete(ctx.config, "dns_subnets")))
      rejected!(ctx, ["dns-add", "app.internal", "172.20.1.5"], cfg: cfg)
    end

    test "wrong arity is rejected", ctx do
      rejected!(ctx, ["dns-list", "x"])
      rejected!(ctx, ["dns-add", "app.internal"])
      rejected!(ctx, ["dns-add", "app.internal", "172.20.1.5", "172.20.1.6"])
      rejected!(ctx, ["dns-clear"])
    end
  end
end
