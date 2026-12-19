defmodule Fusebox.Net do
  @moduledoc """
  Fleet MTU derivation — the single source of truth on the fusebox side (B-655).

  wg0 is the physical ceiling: WireGuard's built-in default MTU is 1420
  (1500 − 80B of WG overhead), and all cross-host VM traffic egresses it.
  Every guest/bridge MTU derives from that one number:

    * guest `eth0` / `fc-bridge` ride wg0 directly            → `primary_mtu/0`
    * guest `eth1` / VXLAN cluster overlay add 50B of encap    → `cluster_mtu/0`

  This mirrors the `wireguard_mtu` anchor in the Ansible `group_vars/all.yml`.
  The host-side nftables MSS clamp reads wg0's *live* MTU via `rt mtu`, so it
  carries no constant at all; these helpers exist so the guest-init and tap
  paths derive the same value programmatically instead of hardcoding it.
  """

  # VXLAN encapsulation overhead over wg0 (outer IP/UDP + VXLAN header).
  @vxlan_overhead 50

  @doc "The WireGuard tunnel MTU — the anchor every other MTU derives from."
  @spec wireguard_mtu() :: pos_integer()
  def wireguard_mtu, do: Application.get_env(:fusebox, :wireguard_mtu, 1420)

  @doc "Guest eth0 / fc-bridge MTU — rides wg0 directly, so equal to the tunnel."
  @spec primary_mtu() :: pos_integer()
  def primary_mtu, do: wireguard_mtu()

  @doc "Guest eth1 / VXLAN cluster MTU — the tunnel minus VXLAN encapsulation."
  @spec cluster_mtu() :: pos_integer()
  def cluster_mtu, do: wireguard_mtu() - @vxlan_overhead

  @doc """
  The public hostname of the OpsCenter control plane for this fleet.

  Configured via `config :fusebox, :ops_center_domain` (rendered into the
  fusebox env from the deployment's own domain — see the `ops-center-mgmt`
  template). The placeholder default must be overridden on any real
  install: the guest `/etc/hosts` hairpin (B-078), the host-facts edge
  probe (B-698) and the HAProxy ops_center fallback route all derive from
  this one value, and `ops-center.example.com` (RFC 2606) resolves to
  nothing if it is left unset.
  """
  @spec ops_center_domain() :: String.t()
  def ops_center_domain do
    # runtime.exs always sets the key, so "unset" arrives as nil or "".
    case Application.get_env(:fusebox, :ops_center_domain) do
      domain when domain in [nil, ""] -> "ops-center.example.com"
      domain -> domain
    end
  end
end
