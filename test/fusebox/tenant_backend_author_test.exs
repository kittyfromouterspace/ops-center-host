defmodule Fusebox.TenantBackendAuthorTest do
  use ExUnit.Case, async: true

  alias Fusebox.HAProxy
  alias Fusebox.TenantBackendAuthor

  # B-087 Phase 2: fusebox authors be_<slug> from ground truth for slugs in the
  # allowlist. These lock the pure/no-op edges; the full authoring is exercised
  # live during the per-slug cutover.

  describe "authored_backends/0" do
    test "reads the :fusebox_authored_backends config list" do
      # Per-slug cutover flips this list; here it reflects whatever config sets.
      assert is_list(TenantBackendAuthor.authored_backends())

      prev = Application.get_env(:fusebox, :fusebox_authored_backends)

      try do
        Application.put_env(:fusebox, :fusebox_authored_backends, ["x", "y"])
        assert TenantBackendAuthor.authored_backends() == ["x", "y"]
      after
        Application.put_env(:fusebox, :fusebox_authored_backends, prev)
      end
    end
  end

  describe "register_tenant_cluster/1 no-op guards" do
    test "ops_center is never tenant-authored (its own pump owns be_ops_center)" do
      assert HAProxy.register_tenant_cluster("ops_center") == :ok
    end

    test "a slug with no established snippet is a no-op (doesn't blank a backend)" do
      # No /etc/haproxy/services.d/<slug>.cfg in the test env → routing not
      # established → leave it to the deriver.
      assert HAProxy.register_tenant_cluster("nonexistent_slug_xyz") == :ok
    end
  end

  describe "port_from_urls/2" do
    test "reads the port from the first server URL" do
      assert HAProxy.port_from_urls(["http://10.1.4.76:4000"], 4000) == 4000
      assert HAProxy.port_from_urls(["http://10.1.5.44:4001"], 4000) == 4001
    end

    test "falls back to the default when absent/empty" do
      assert HAProxy.port_from_urls([], 4000) == 4000
      assert HAProxy.port_from_urls(["not a url"], 4000) == 4000
    end
  end

  describe "health_path_from/1" do
    test "extracts the httpchk path" do
      snippet = """
      backend be_x
          option httpchk GET /healthz
          server s4 10.1.4.76:4000 check cookie s4
      """

      assert HAProxy.health_path_from(snippet) == "/healthz"
    end

    test "defaults to /health when no httpchk line" do
      assert HAProxy.health_path_from("backend be_x\n    server s4 192.0.2.4:4000\n") == "/health"
    end
  end

  # B-634: the post-author verify. `live_vm_status/3` is the pure divergence core —
  # given loaded HAProxy server addrs, running kernel-truth web IPs, and whether the
  # cluster scan was complete, decide whether the backend serves a live VM.
  describe "live_vm_status/3" do
    test "stale: live VMs exist but HAProxy points at none of them (the 2026-07-15 503)" do
      loaded = MapSet.new(["10.1.4.42", "10.1.5.43"])
      running = MapSet.new(["10.1.4.70", "10.1.5.42"])
      assert TenantBackendAuthor.live_vm_status(loaded, running, true) == :stale
    end

    test "ok: make-before-break — old IP still a live VM, so the intersection is non-empty" do
      # mid-swap: loaded keeps the still-serving old local IP + the new peer IP;
      # kernel truth has both alive. Must NOT be flagged stale.
      loaded = MapSet.new(["10.1.4.42", "10.1.5.43"])
      running = MapSet.new(["10.1.4.42", "10.1.5.43", "10.1.4.70"])
      assert TenantBackendAuthor.live_vm_status(loaded, running, true) == :ok
    end

    test "ok: loaded is a subset of running (incomplete membership is not a stale-503)" do
      loaded = MapSet.new(["10.1.4.42"])
      running = MapSet.new(["10.1.4.42", "10.1.5.43"])
      assert TenantBackendAuthor.live_vm_status(loaded, running, true) == :ok
    end

    test "ok: no live VM anywhere — nothing to converge to, never act/blank" do
      assert TenantBackendAuthor.live_vm_status(MapSet.new(["192.0.2.4"]), MapSet.new(), true) ==
               :ok

      assert TenantBackendAuthor.live_vm_status(:error, MapSet.new(), false) == :ok
    end

    test "indeterminate: incomplete peer scan — don't act on partial info" do
      loaded = MapSet.new(["10.1.4.42"])
      running = MapSet.new(["10.1.4.70"])
      assert TenantBackendAuthor.live_vm_status(loaded, running, false) == :indeterminate
    end

    test "indeterminate: HAProxy socket unreadable" do
      running = MapSet.new(["10.1.4.70"])
      assert TenantBackendAuthor.live_vm_status(:error, running, true) == :indeterminate
    end
  end
end
