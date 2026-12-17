defmodule Fusebox.NetTest do
  use ExUnit.Case, async: true

  alias Fusebox.Net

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
