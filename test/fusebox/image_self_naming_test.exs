defmodule Fusebox.ImageSelfNamingTest do
  @moduledoc """
  B-815: the VM names itself from the address it actually holds.

  Until now the control plane computed the address and wrote RELEASE_NODE into
  the env; when the two disagreed the VM booted non-distributed while every
  health signal stayed green (B-813). These tests pin the snippet's three
  hazards, each of which has already cost an incident somewhere on this fleet.
  """
  use ExUnit.Case, async: true

  @snippet Fusebox.Image.self_naming_snippet()

  defp run(env, command) do
    script = """
    set -e
    RELEASE_COMMAND=#{command}
    #{env}
    #{@snippet}
    echo "RELEASE_NODE=${RELEASE_NODE:-}"
    echo "CLUSTER_IP=${CLUSTER_IP:-}"
    echo "ELIXIR_ERL_OPTIONS=${ELIXIR_ERL_OPTIONS:-}"
    """

    {out, 0} = System.cmd("sh", ["-c", script], stderr_to_stdout: true)

    out
    |> String.split("\n", trim: true)
    |> Map.new(fn line ->
      [k, v] = String.split(line, "=", parts: 2)
      {k, v}
    end)
  end

  # Every VM on this fleet has `ip`; detection matches on PREFIX because an
  # ops_center VM holds BOTH its fc-bridge address and a 10.10.<id>.x overlay
  # address, and must be named on the overlay.
  defp fake_ip_on_path(addrs) do
    dir = Path.join(System.tmp_dir!(), "fb-ip-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    lines =
      Enum.map_join(addrs, "\n", fn {dev, cidr} -> "1: #{dev}    inet #{cidr} scope global" end)

    File.write!(Path.join(dir, "ip"), "#!/bin/sh\ncat <<'X'\n#{lines}\nX\n")
    File.chmod!(Path.join(dir, "ip"), 0o755)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "the address is taken from the interface, not from the control plane" do
    test "RELEASE_NODE names the address the VM actually holds" do
      dir = fake_ip_on_path([{"eth0", "10.1.7.61/24"}])

      env = """
      export PATH=#{dir}:$PATH
      RELEASE_NODE_PREFIX=my_app_abc123
      CLUSTER_ADDR_PREFIX=10.1.7.
      CLUSTER_IP=10.1.7.99
      ELIXIR_ERL_OPTIONS="-kernel inet_dist_use_interface {10,1,7,99} -kernel inet_dist_connect_timeout 10000"
      """

      out = run(env, "daemon")

      assert out["RELEASE_NODE"] == "my_app_abc123@10.1.7.61",
             "the control plane said .99; the VM holds .61 and must be named .61"

      assert out["CLUSTER_IP"] == "10.1.7.61"
      assert out["ELIXIR_ERL_OPTIONS"] =~ "inet_dist_use_interface {10,1,7,61}"
      refute out["ELIXIR_ERL_OPTIONS"] =~ "{10,1,7,99}"
    end

    test "a VXLAN VM is named on the OVERLAY, not its fc-bridge address" do
      # This is why detection matches a prefix rather than taking the first
      # non-loopback address — an ops_center VM really does hold both.
      dir = fake_ip_on_path([{"eth0", "10.1.5.97/24"}, {"cluster_tap", "10.10.1.212/24"}])

      env = """
      export PATH=#{dir}:$PATH
      RELEASE_NODE_PREFIX=ops_center_abc123
      CLUSTER_ADDR_PREFIX=10.10.1.
      CLUSTER_IP=10.10.1.212
      """

      out = run(env, "start")

      assert out["RELEASE_NODE"] == "ops_center_abc123@10.10.1.212"
      refute out["RELEASE_NODE"] =~ "10.1.5.97"
    end
  end

  describe "it must never make things worse" do
    test "`-heart` survives the ELIXIR_ERL_OPTIONS edit" do
      # A duplicated or lost `-heart` makes init:get_argument(heart) return
      # {ok,[[],[]]}, crashing heart's check_start_heart/0 and breaking its
      # kill-then-restart — stale daemons accumulated into an OOM on
      # 2026-06-05. The edit must be surgical, never a rebuild.
      dir = fake_ip_on_path([{"eth0", "10.1.7.61/24"}])

      env = """
      export PATH=#{dir}:$PATH
      RELEASE_NODE_PREFIX=my_app_abc123
      CLUSTER_ADDR_PREFIX=10.1.7.
      CLUSTER_IP=10.1.7.99
      ELIXIR_ERL_OPTIONS="-kernel inet_dist_use_interface {10,1,7,99} -kernel inet_dist_connect_timeout 10000 -heart"
      """

      out = run(env, "daemon")

      assert out["ELIXIR_ERL_OPTIONS"] =~ "inet_dist_use_interface {10,1,7,61}"

      assert length(String.split(out["ELIXIR_ERL_OPTIONS"], "-heart")) == 2,
             "exactly one -heart must survive: #{out["ELIXIR_ERL_OPTIONS"]}"

      assert out["ELIXIR_ERL_OPTIONS"] =~ "inet_dist_connect_timeout 10000"
    end

    test "no matching address leaves the supplied values untouched" do
      # Worst case must be exactly today's behaviour, never a nameless VM.
      dir = fake_ip_on_path([{"eth0", "10.0.0.5/24"}])

      env = """
      export PATH=#{dir}:$PATH
      RELEASE_NODE_PREFIX=my_app_abc123
      CLUSTER_ADDR_PREFIX=10.1.7.
      RELEASE_NODE=my_app_abc123@10.1.7.99
      CLUSTER_IP=10.1.7.99
      """

      out = run(env, "daemon")

      assert out["RELEASE_NODE"] == "my_app_abc123@10.1.7.99"
      assert out["CLUSTER_IP"] == "10.1.7.99"
    end

    test "a project with no prefix supplied is completely unaffected" do
      dir = fake_ip_on_path([{"eth0", "10.1.7.61/24"}])

      env = """
      export PATH=#{dir}:$PATH
      RELEASE_NODE=legacy@10.1.7.99
      CLUSTER_IP=10.1.7.99
      """

      out = run(env, "daemon")

      assert out["RELEASE_NODE"] == "legacy@10.1.7.99"
      assert out["CLUSTER_IP"] == "10.1.7.99"
    end

    test "rpc/remote get the corrected NAME but the dist bind is left alone" do
      # `rpc` must target the real node, but only start/daemon may touch
      # CLUSTER_IP / the dist interface — matching the gate the project's own
      # env.sh already uses.
      dir = fake_ip_on_path([{"eth0", "10.1.7.61/24"}])

      env = """
      export PATH=#{dir}:$PATH
      RELEASE_NODE_PREFIX=my_app_abc123
      CLUSTER_ADDR_PREFIX=10.1.7.
      CLUSTER_IP=10.1.7.99
      """

      out = run(env, "rpc")

      assert out["RELEASE_NODE"] == "my_app_abc123@10.1.7.61"
      assert out["CLUSTER_IP"] == "10.1.7.99", "rpc must not rewrite the dist bind"
    end
  end
end
