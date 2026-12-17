defmodule Fusebox.ValidateTest do
  use ExUnit.Case, async: true

  alias Fusebox.Validate

  describe "vm_name/1" do
    test "accepts fleet VM names" do
      for n <- ~w(app-0123456789ab pool-base-1 ws-user-workspace build-vm my_app-v1712800000) do
        assert {:ok, ^n} = Validate.vm_name(n), n
      end
    end

    test "rejects traversal, separators, whitespace, empties" do
      for n <- ["../etc", "a/b", "a b", "", "a\nb", "-x", String.duplicate("a", 200), nil] do
        assert {:error, {:invalid, :vm_name, _}} = Validate.vm_name(n)
      end
    end
  end

  describe "slug/1" do
    test "accepts project slugs" do
      for s <- ~w(ops_center my-app app2) do
        assert {:ok, ^s} = Validate.slug(s)
      end
    end

    test "rejects anything that could become a path or argument" do
      for s <- ["../x", "a/b", "A", "-rf", "a;b", "", "a.b"] do
        assert {:error, {:invalid, :slug, _}} = Validate.slug(s)
      end
    end
  end

  describe "domain/1" do
    test "accepts hostnames" do
      for d <- ~w(example.com app.example.org a-b.c.example.net xn--bcher-kva.example) do
        assert {:ok, ^d} = Validate.domain(d)
      end
    end

    test "rejects newline injection, wildcards, spaces and junk" do
      for d <- [
            "example.com\n    use_backend evil",
            "*.example.com",
            "example.com other.com",
            "localhost",
            "-bad.example.com",
            "ex ample.com",
            "example..com",
            "Example.COM"
          ] do
        assert {:error, {:invalid, :domain, _}} = Validate.domain(d), inspect(d)
      end
    end
  end

  describe "http_path/1" do
    test "accepts health paths" do
      for p <- ~w(/health /api/health?full=1 /_status) do
        assert {:ok, ^p} = Validate.http_path(p)
      end
    end

    test "rejects newlines, spaces, relative paths" do
      for p <- ["/health\n    http-request deny", "/a b", "health", ""] do
        assert {:error, {:invalid, :http_path, _}} = Validate.http_path(p)
      end
    end
  end

  describe "sha256/1 and hash12/1" do
    test "hex digests" do
      sha = String.duplicate("a", 64)
      assert {:ok, ^sha} = Validate.sha256(sha)
      assert {:error, _} = Validate.sha256("a; rm")
      assert {:ok, "0123456789ab"} = Validate.hash12("0123456789ab")
      assert {:error, _} = Validate.hash12("0123456789abc")
    end
  end

  describe "zfs_dataset/1" do
    test "accepts dataset names" do
      for d <- ~w(tank/meili/app tank/vm-1@snap-2 rpool/data/x:y) do
        assert {:ok, ^d} = Validate.zfs_dataset(d)
      end
    end

    test "rejects option injection and shell metacharacters" do
      for d <- ["-o x", "tank/a b", "tank/a;b", "tank/../x", "tank/a|b", "tank/$(id)"] do
        assert {:error, {:invalid, :zfs_dataset, _}} = Validate.zfs_dataset(d)
      end
    end
  end

  describe "port/1" do
    test "integers in range" do
      assert {:ok, 22} = Validate.port(22)
      assert {:error, _} = Validate.port(0)
      assert {:error, _} = Validate.port(70_000)
      assert {:error, _} = Validate.port("22")
    end
  end

  describe "route_domain/1" do
    test "accepts a domain or one leading wildcard label" do
      assert {:ok, "app.example.com"} = Validate.route_domain("app.example.com")
      assert {:ok, "*.example.com"} = Validate.route_domain("*.example.com")
    end

    test "rejects inner wildcards and injection" do
      for d <- [
            "a.*.example.com",
            "*.*.example.com",
            "*",
            "*.com\nuse_backend x",
            "**.example.com"
          ] do
        assert {:error, {:invalid, :route_domain, _}} = Validate.route_domain(d), inspect(d)
      end
    end
  end

  describe "artifact_hash/1, hwm/1, ssh_target/1" do
    test "artifact hashes are lowercase hex" do
      assert {:ok, _} = Validate.artifact_hash("abcdef0123456789")
      assert {:error, _} = Validate.artifact_hash("../x")
      assert {:error, _} = Validate.artifact_hash("ab")
    end

    test "high-water marks are plain tokens" do
      assert {:ok, _} = Validate.hwm("1712800000")
      assert {:ok, _} = Validate.hwm("2026-12-17T10_00")
      assert {:error, _} = Validate.hwm("1; rm -rf /")
    end

    test "ssh targets are user@host" do
      assert {:ok, _} = Validate.ssh_target("root@10.0.0.2")
      assert {:ok, _} = Validate.ssh_target("backup@replica.example.com")
      assert {:error, _} = Validate.ssh_target("-oProxyCommand=x")
      assert {:error, _} = Validate.ssh_target("root@host;id")
      assert {:error, _} = Validate.ssh_target("host-only")
    end
  end

  test "all/1 returns the first error" do
    assert :ok = Validate.all([{:slug, "app"}, {:domain, "a.example.com"}])
    assert {:error, {:invalid, :domain, _}} = Validate.all([{:slug, "app"}, {:domain, "*.x.com"}])
  end
end
