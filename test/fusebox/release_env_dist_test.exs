defmodule Fusebox.ReleaseEnvDistTest do
  @moduledoc """
  The host agent's Erlang distribution gives root-equivalent RPC to anyone
  holding the cookie. The release env script therefore (1) binds distribution
  and epmd to the node's own address instead of every interface, and
  (2) refuses to start a daemon without an explicit, non-trivial cookie (the
  build-time `releases/COOKIE` ships inside every tarball).
  """
  use ExUnit.Case, async: true

  @env_sh Path.expand("../../rel/env.sh.eex", __DIR__)
  @strong String.duplicate("k", 40)

  defp source(env) do
    script = """
    #{Enum.map_join(env, "\n", fn {k, v} -> "export #{k}='#{v}'" end)}
    FUSEBOX_ENV_FILE=/nonexistent
    . #{@env_sh}
    echo "ELIXIR_ERL_OPTIONS=${ELIXIR_ERL_OPTIONS:-}"
    echo "ERL_EPMD_ADDRESS=${ERL_EPMD_ADDRESS:-}"
    """

    System.cmd("sh", ["-c", script], stderr_to_stdout: true)
  end

  defp vars(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.filter(&String.contains?(&1, "="))
    |> Map.new(fn line ->
      [k, v] = String.split(line, "=", parts: 2)
      {k, v}
    end)
  end

  test "daemon binds distribution and epmd to the node's IPv4 address" do
    {out, 0} =
      source(%{
        "RELEASE_COMMAND" => "daemon",
        "RELEASE_NODE" => "fusebox@10.1.2.3",
        "RELEASE_COOKIE" => @strong
      })

    v = vars(out)
    assert v["ELIXIR_ERL_OPTIONS"] =~ "-kernel inet_dist_use_interface {10,1,2,3}"
    assert v["ERL_EPMD_ADDRESS"] == "127.0.0.1,10.1.2.3"
  end

  test "FUSEBOX_DIST_INTERFACE overrides the address derived from the node name" do
    {out, 0} =
      source(%{
        "RELEASE_COMMAND" => "daemon",
        "RELEASE_NODE" => "fusebox@host.internal",
        "FUSEBOX_DIST_INTERFACE" => "192.0.2.10",
        "RELEASE_COOKIE" => @strong
      })

    v = vars(out)
    assert v["ELIXIR_ERL_OPTIONS"] =~ "inet_dist_use_interface {192,0,2,10}"
    assert v["ERL_EPMD_ADDRESS"] == "127.0.0.1,192.0.2.10"
  end

  test "a malformed FUSEBOX_DIST_INTERFACE refuses to start" do
    {out, code} =
      source(%{
        "RELEASE_COMMAND" => "daemon",
        "RELEASE_NODE" => "fusebox@10.1.2.3",
        "FUSEBOX_DIST_INTERFACE" => "10.1.2.3; id",
        "RELEASE_COOKIE" => @strong
      })

    assert code != 0
    assert out =~ "FUSEBOX_DIST_INTERFACE"
  end

  test "daemon refuses to start without RELEASE_COOKIE" do
    {out, code} = source(%{"RELEASE_COMMAND" => "daemon", "RELEASE_NODE" => "fusebox@10.1.2.3"})
    assert code != 0
    assert out =~ "RELEASE_COOKIE"
  end

  test "daemon refuses a short or well-known cookie" do
    for cookie <- ["short", "fusebox_secret"] do
      {_out, code} =
        source(%{
          "RELEASE_COMMAND" => "daemon",
          "RELEASE_NODE" => "fusebox@10.1.2.3",
          "RELEASE_COOKIE" => cookie
        })

      assert code != 0, cookie
    end
  end

  test "FUSEBOX_DIST_TLS_OPTFILE switches distribution to TLS" do
    optfile = Path.join(System.tmp_dir!(), "ssl_dist-#{System.unique_integer([:positive])}.conf")
    File.write!(optfile, "[].\n")
    on_exit(fn -> File.rm(optfile) end)

    {out, 0} =
      source(%{
        "RELEASE_COMMAND" => "daemon",
        "RELEASE_NODE" => "fusebox@10.1.2.3",
        "RELEASE_COOKIE" => @strong,
        "FUSEBOX_DIST_TLS_OPTFILE" => optfile
      })

    assert vars(out)["ELIXIR_ERL_OPTIONS"] =~ "-proto_dist inet_tls -ssl_dist_optfile #{optfile}"
  end

  test "a missing TLS options file refuses to start" do
    {out, code} =
      source(%{
        "RELEASE_COMMAND" => "daemon",
        "RELEASE_NODE" => "fusebox@10.1.2.3",
        "RELEASE_COOKIE" => @strong,
        "FUSEBOX_DIST_TLS_OPTFILE" => "/nonexistent/ssl_dist.conf"
      })

    assert code != 0
    assert out =~ "FUSEBOX_DIST_TLS_OPTFILE"
  end

  test "non-daemon commands (rpc/eval/remote) are not gated" do
    {_out, 0} = source(%{"RELEASE_COMMAND" => "rpc", "RELEASE_NODE" => "fusebox@10.1.2.3"})
  end
end
