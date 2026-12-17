defmodule Fusebox.ImageInitResolvTest do
  @moduledoc """
  B-2497 (the fusebox half of B-1434): the guest init must leave
  /etc/resolv.conf world-readable.

  `echo ... > /etc/resolv.conf` truncates but keeps the mode of an existing
  file, and runtime-base.ext4 ships it 0700. The app runs as the non-root `app`
  user, so with a 0700 file its BEAM loads no nameservers and every lookup
  fails :nxdomain for the VM's whole life. reports could not
  resolve anything from 2026-10-31 to 2026-11-04 because of exactly this.
  """
  use ExUnit.Case, async: true

  alias Fusebox.Image

  test "init sets resolv.conf to 0644 right after writing it" do
    lines = String.split(Image.render_init_script(), "\n")

    write =
      Enum.find_index(lines, &(&1 =~ ~r{^\s*echo "nameserver \$GATEWAY" > /etc/resolv\.conf}))

    chmod = Enum.find_index(lines, &(&1 =~ ~r{^\s*chmod 644 /etc/resolv\.conf\s*$}))

    assert write, "init no longer writes /etc/resolv.conf the expected way"

    assert chmod,
           "init must chmod 644 /etc/resolv.conf (a 0700 base image would leave the app user without DNS)"

    assert chmod > write, "the chmod must come after the write"

    # Nothing between the write and the chmod may reopen it with a mode.
    between = Enum.slice(lines, (write + 1)..(chmod - 1)//1)

    refute Enum.any?(
             between,
             &(&1 =~ ~r{/etc/resolv\.conf} and not String.starts_with?(String.trim(&1), "#"))
           )
  end
end
