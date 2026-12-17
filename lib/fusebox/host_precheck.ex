defmodule Fusebox.HostPrecheck do
  @moduledoc """
  Read-only pre-reboot checks ops_center's RebootCampaign asks a host for
  before it proposes a reboot (2026-10-03).

  `nftables/0` answers the runbook's step 1 mechanically. The prerequisite is
  "the on-disk ruleset is the one that will load at boot": a boot-time nftables
  load failure leaves the host with no firewall, no NAT and no cross-server VM
  forwarding while every other unit looks healthy (host4, 2026-09-03). `nft
  -c` parses and validates `/etc/nftables.conf` against the running kernel
  WITHOUT loading it — the same load boot will attempt, minus the effect.

  ## Sudoers

  One exact-argument grant (infrastructure/roles/fusebox/templates/sudoers.j2):

      fusebox ALL=(root) NOPASSWD: /usr/sbin/nft -c -f /etc/nftables.conf

  It can check that one file and nothing else; it cannot load a ruleset.
  """

  @conf "/etc/nftables.conf"

  @doc "Validate the boot-time ruleset. `{:ok, %{file: path}}` or `{:error, reason}`."
  @spec nftables() :: {:ok, map()} | {:error, term()}
  def nftables do
    case run_cmd(["sudo", "-n", "/usr/sbin/nft", "-c", "-f", @conf]) do
      {_out, 0} -> {:ok, %{file: @conf}}
      {out, code} -> {:error, {:nft_check_failed, code, String.slice(out, 0, 500)}}
    end
  rescue
    e -> {:error, {:nft_check_raised, Exception.message(e)}}
  end

  defp run_cmd([program | args]) do
    case Application.get_env(:fusebox, __MODULE__, [])[:cmd] do
      nil -> System.cmd(program, args, stderr_to_stdout: true)
      fun when is_function(fun, 2) -> fun.(program, args)
    end
  end
end
