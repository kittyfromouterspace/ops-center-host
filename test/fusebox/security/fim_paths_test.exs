defmodule Fusebox.Security.FimPathsTest do
  @moduledoc """
  B-5119: the guest resolver's config is integrity-watched. Ansible owns it
  (role `unbound`); a hand edit changes what every VM on the host resolves.
  """
  use ExUnit.Case, async: true

  test "the unbound config and its drop-in are watched" do
    paths = Fusebox.Security.PeriodicScanner.fim_paths()
    assert "/etc/unbound/unbound.conf" in paths
    assert "/etc/systemd/system/unbound.service.d/restart.conf" in paths
  end
end
