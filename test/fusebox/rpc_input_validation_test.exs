defmodule Fusebox.RpcInputValidationTest do
  @moduledoc """
  RPC entry points refuse names that would become paths, proxy config lines
  or shell words, before touching the filesystem or a command.
  """
  use ExUnit.Case, async: true

  alias Fusebox.{ControlPlane, HAProxy, Traefik}
  alias Fusebox.Zfs, as: ZFS

  @svc %{
    id: "app-1",
    name: "app",
    servers: ["http://10.0.0.5:4000"],
    domains: ["app.example.com"]
  }

  describe "HAProxy" do
    test "register_service refuses a domain with a newline" do
      bad = %{@svc | domains: ["app.example.com\n    use_backend be_evil"]}
      assert {:error, {:invalid, :route_domain, _}} = HAProxy.register_service(bad)
    end

    test "register_service refuses a health path with a newline" do
      bad = Map.put(@svc, :health_check, %{path: "/health\n    http-request deny"})
      assert {:error, {:invalid, :http_path, _}} = HAProxy.register_service(bad)
    end

    test "register_service refuses a traversing service id" do
      assert {:error, {:invalid, :vm_name, _}} =
               HAProxy.register_service(%{@svc | id: "../../etc/x"})
    end

    test "register_service refuses a backend name with spaces" do
      assert {:error, {:invalid, :slug, _}} = HAProxy.register_service(%{@svc | name: "app x"})
    end

    test "deregister_service refuses a traversing id" do
      assert {:error, {:invalid, :vm_name, _}} = HAProxy.deregister_service("../../etc/passwd")
    end
  end

  describe "Traefik" do
    test "register_service refuses a backtick in a domain" do
      bad = %{@svc | domains: ["a.example.com`) || PathPrefix(`/"]}
      assert {:error, {:invalid, :route_domain, _}} = Traefik.register_service(bad)
    end

    test "deregister_service refuses a traversing id" do
      assert {:error, {:invalid, :vm_name, _}} = Traefik.deregister_service("../x")
    end
  end

  describe "ControlPlane" do
    test "apply_version_bare_metal refuses a traversing slug" do
      assert {:error, {:invalid, :slug, _}} =
               ControlPlane.apply_version_bare_metal("../../etc", "abcdef0123456789")
    end

    test "apply_version_bare_metal refuses a non-hex hash" do
      assert {:error, {:invalid, :artifact_hash, _}} =
               ControlPlane.apply_version_bare_metal("app", "x/../../y")
    end
  end

  describe "ZFS.build_send_pipeline" do
    @opts [ssh_target: "root@10.0.0.2", ssh_key: "/etc/fusebox/replication_key"]

    test "builds for valid input" do
      assert ZFS.build_send_pipeline("tank/meili", "tank/meili-replica", "1712800000", @opts) =~
               "zfs recv -F tank/meili-replica"
    end

    test "raises on a shell metacharacter in any input" do
      for {ds, peer, hwm, opts} <- [
            {"tank/meili", "tank/x; id", "1", @opts},
            {"tank/meili", "tank/x", "1$(id)", @opts},
            {"tank/meili", "tank/x", "1", Keyword.put(@opts, :ssh_target, "root@h;id")},
            {"tank/meili", "tank/x", "1", Keyword.put(@opts, :from_hwm, "0 | id")},
            {"tank/meili", "tank/x", "1", Keyword.put(@opts, :ssh_key, "/k; id")}
          ] do
        assert_raise ArgumentError, fn -> ZFS.build_send_pipeline(ds, peer, hwm, opts) end
      end
    end
  end
end
