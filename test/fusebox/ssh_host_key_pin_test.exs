defmodule Fusebox.SSHHostKeyPinTest do
  @moduledoc """
  Per-VM host-key pinning (trust on first use, per VM lifetime): the first
  fingerprint seen is recorded in the VM's per-instance ssh dir; a different
  key later — e.g. another guest that took over the IP — is refused.
  """
  use ExUnit.Case, async: true

  alias Fusebox.SSH

  setup do
    dir = Path.join(System.tmp_dir!(), "pin-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "first use records the fingerprint 0600 and accepts", %{dir: dir} do
    assert SSH.host_key_accept?(dir, ~c"10.0.0.5", ~c"SHA256:aaa")
    pin = Path.join(dir, "known_host_fingerprint")
    assert File.read!(pin) == "SHA256:aaa"
    assert Bitwise.band(File.stat!(pin).mode, 0o777) == 0o600
  end

  test "the same key is accepted again, a different one refused", %{dir: dir} do
    assert SSH.host_key_accept?(dir, ~c"10.0.0.5", ~c"SHA256:aaa")
    assert SSH.host_key_accept?(dir, ~c"10.0.0.5", ~c"SHA256:aaa")
    refute SSH.host_key_accept?(dir, ~c"10.0.0.5", ~c"SHA256:bbb")
  end

  test "connect options pin when a per-VM dir is known", %{dir: dir} do
    opts = SSH.host_key_opts(dir)

    assert {:silently_accept_hosts, {:sha256, fun}} =
             List.keyfind(opts, :silently_accept_hosts, 0)

    assert is_function(fun, 2)
  end
end
