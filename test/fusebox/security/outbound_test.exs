defmodule Fusebox.Security.OutboundTest do
  use ExUnit.Case, async: true

  alias Fusebox.Security.{Event, Outbound, PeriodicScanner}

  # /proc/net/tcp stores IPv4 addresses as little-endian hex: 0100007F is
  # 127.0.0.1, 0A50010A is 10.1.80.10 read backwards... so build rows from
  # real addresses instead of hand-writing hex.
  defp hex4({a, b, c, d}),
    do:
      [d, c, b, a] |> Enum.map_join(&(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0")))

  defp row(slot, {laddr, lport}, {raddr, rport}, state) do
    "#{slot}: #{hex4(laddr)}:#{port_hex(lport)} #{hex4(raddr)}:#{port_hex(rport)} #{state} 0 0 0"
  end

  defp port_hex(p), do: p |> Integer.to_string(16) |> String.pad_leading(4, "0")

  defp table(rows), do: Enum.join(["  sl  local_address rem_address   st" | rows], "\n")

  @cfg %{
    internal_cidrs: ["10.80.0.0/16", "172.20.0.0/16"],
    allowlist: ["198.51.100.0/24:443", "203.0.113.7"]
  }

  describe "decode_addr/1" do
    test "IPv4 little-endian hex decodes to the real address" do
      assert Outbound.decode_addr("0100007F") == {127, 0, 0, 1}
      assert Outbound.decode_addr(hex4({10, 80, 1, 1})) == {10, 80, 1, 1}
    end

    test "IPv6 and IPv4-mapped IPv6" do
      assert Outbound.decode_addr("00000000000000000000000001000000") == {0, 0, 0, 0, 0, 0, 0, 1}
      assert Outbound.decode_addr("0000000000000000FFFF00000100007F") == {127, 0, 0, 1}
    end
  end

  describe "cidr matching" do
    test "prefixes are compared on parsed addresses, not hex strings" do
      assert Outbound.in_cidr?({10, 80, 3, 1}, "10.80.0.0/16")
      refute Outbound.in_cidr?({10, 81, 0, 1}, "10.80.0.0/16")
      assert Outbound.in_cidr?({172, 20, 5, 9}, "172.20.0.0/16")
      assert Outbound.in_cidr?({203, 0, 113, 7}, "203.0.113.7")
      assert Outbound.in_cidr?({0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}, "2001:db8::/32")
      refute Outbound.in_cidr?({10, 80, 3, 1}, "2001:db8::/32")
    end
  end

  describe "unexpected/2" do
    test "inbound client connections to a listener are not outbound" do
      content =
        table([
          row(0, {{0, 0, 0, 0}, 443}, {{0, 0, 0, 0}, 0}, "0A"),
          row(1, {{192, 0, 2, 10}, 443}, {{8, 8, 4, 4}, 51_000}, "01")
        ])

      assert Outbound.unexpected(PeriodicScanner.parse_proc_net_content(content), @cfg) == []
    end

    test "loopback, mesh and bridge peers are skipped" do
      content =
        table([
          row(0, {{127, 0, 0, 1}, 40_000}, {{127, 0, 0, 1}, 5432}, "01"),
          row(1, {{10, 80, 1, 1}, 40_001}, {{10, 80, 2, 1}, 9200}, "01"),
          row(2, {{172, 20, 1, 1}, 40_002}, {{172, 20, 1, 12}, 4000}, "01")
        ])

      assert Outbound.unexpected(PeriodicScanner.parse_proc_net_content(content), @cfg) == []
    end

    test "allowlisted destinations pass, others are reported once per destination" do
      content =
        table([
          row(0, {{192, 0, 2, 10}, 40_000}, {{198, 51, 100, 9}, 443}, "01"),
          row(1, {{192, 0, 2, 10}, 40_001}, {{203, 0, 113, 7}, 22}, "01"),
          row(2, {{192, 0, 2, 10}, 40_002}, {{198, 51, 100, 9}, 80}, "01"),
          row(3, {{192, 0, 2, 10}, 40_003}, {{198, 51, 100, 9}, 80}, "02"),
          row(4, {{192, 0, 2, 10}, 40_004}, {{93, 184, 216, 34}, 4444}, "06")
        ])

      assert [%{remote: "198.51.100.9", remote_port: 80}] =
               Outbound.unexpected(PeriodicScanner.parse_proc_net_content(content), @cfg)
    end
  end

  describe "events/2 by mode" do
    @hit [%{remote: "198.51.100.9", remote_port: 80, local_port: 40_002}]

    test "off and log modes raise no security event" do
      assert Outbound.events(@hit, :off) == []
      assert Outbound.events(@hit, :log) == []
    end

    test "alert mode raises one warning per destination" do
      assert [%Event{rule: "host_unexpected_outbound", severity: :warning, metadata: m}] =
               Outbound.events(@hit, :alert)

      assert m["remote"] == "198.51.100.9" and m["remote_port"] == 80
    end
  end

  describe "parse_allow_entry/1" do
    test "accepts CIDRs, single addresses and optional ports, rejects garbage" do
      assert {:ok, {"198.51.100.0/24", 443}} = Outbound.parse_allow_entry("198.51.100.0/24:443")
      assert {:ok, {"203.0.113.7", nil}} = Outbound.parse_allow_entry("203.0.113.7")
      assert {:ok, {"2001:db8::/32", 443}} = Outbound.parse_allow_entry("[2001:db8::/32]:443")
      assert {:ok, {"2001:db8::/32", nil}} = Outbound.parse_allow_entry("2001:db8::/32")
      assert :error = Outbound.parse_allow_entry("example.com:443")
      assert :error = Outbound.parse_allow_entry("10.0.0.0/33")
    end
  end
end
