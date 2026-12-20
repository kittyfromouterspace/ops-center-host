defmodule Fusebox.NetTest do
  use ExUnit.Case, async: false

  alias Fusebox.Net

  describe "ops_center_domain/0" do
    setup do
      original = Application.fetch_env(:fusebox, :ops_center_domain)

      on_exit(fn ->
        case original do
          {:ok, v} -> Application.put_env(:fusebox, :ops_center_domain, v)
          :error -> Application.delete_env(:fusebox, :ops_center_domain)
        end
      end)
    end

    test "returns the configured domain" do
      Application.put_env(:fusebox, :ops_center_domain, "ops.example.net")
      assert Net.ops_center_domain() == "ops.example.net"
    end

    # runtime.exs sets the key from FUSEBOX_OPS_CENTER_DOMAIN / OPS_CENTER_URL,
    # so an unset environment arrives as an explicit nil or "", not as a
    # missing key; both must still mean "unset".
    test "nil or empty falls back to the placeholder, never to nil" do
      for unset <- [nil, ""] do
        Application.put_env(:fusebox, :ops_center_domain, unset)
        assert Net.ops_center_domain() == "ops-center.example.com"
      end
    end
  end

  describe "fleet MTU derivation (B-655)" do
    test "primary_mtu equals the WireGuard tunnel MTU (eth0 rides wg0 directly)" do
      assert Net.primary_mtu() == Net.wireguard_mtu()
      assert Net.primary_mtu() == 1420
    end

    test "cluster_mtu is the tunnel minus VXLAN encapsulation (eth1)" do
      assert Net.cluster_mtu() == Net.wireguard_mtu() - 50
      assert Net.cluster_mtu() == 1370
    end

    test "everything derives from the single wireguard_mtu anchor" do
      original = Application.get_env(:fusebox, :wireguard_mtu)

      try do
        Application.put_env(:fusebox, :wireguard_mtu, 1400)
        assert Net.primary_mtu() == 1400
        assert Net.cluster_mtu() == 1350
      after
        Application.put_env(:fusebox, :wireguard_mtu, original)
      end
    end
  end
end
