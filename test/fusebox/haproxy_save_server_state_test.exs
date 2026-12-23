defmodule Fusebox.HAProxySaveServerStateTest do
  @moduledoc """
  B-5194: `Fusebox.HAProxy.save_server_state/0` is the one server-state save
  in front of every HAProxy reload. The haproxy unit's `ExecReload` calls it
  over `fusebox-ctl eval`, so it must work as a plain function call, report
  failures instead of raising, and never replace the state file with anything
  but a real `show servers state` dump.

  A local Unix listener stands in for the Runtime API socket.
  """
  use ExUnit.Case, async: false

  alias Fusebox.HAProxy

  @header "1\n# be_id be_name srv_id srv_name srv_addr srv_op_state srv_admin_state srv_uweight srv_iweight srv_time_since_last_change srv_check_status srv_check_result srv_check_health srv_check_state srv_agent_state bk_f_forced_id srv_f_forced_id srv_fqdn srv_port srvrecord srv_use_ssl srv_check_port srv_check_addr srv_agent_addr srv_agent_port"

  defp line(be, id, srv, addr, op, admin),
    do: "10 #{be} #{id} #{srv} #{addr} #{op} #{admin} 1 1 0 15 3 3 6 0 0 0 - 4000 - 0 0 - - 0"

  defp dump(lines), do: Enum.join([@header | lines], "\n") <> "\n"

  setup do
    dir =
      Path.join(System.tmp_dir!(), "b5194-" <> Base.url_encode64(:crypto.strong_rand_bytes(9)))

    File.mkdir_p!(dir)
    sock = Path.join(dir, "rt.sock")
    state = Path.join(dir, "server-state")

    saved =
      for k <- [:haproxy_runtime_socket, :haproxy_server_state_file, :fusebox_static_edge],
          do: {k, Application.fetch_env(:fusebox, k)}

    Application.put_env(:fusebox, :haproxy_runtime_socket, sock)
    Application.put_env(:fusebox, :haproxy_server_state_file, state)
    Application.put_env(:fusebox, :fusebox_static_edge, false)

    on_exit(fn ->
      for {k, v} <- saved do
        case v do
          {:ok, val} -> Application.put_env(:fusebox, k, val)
          :error -> Application.delete_env(:fusebox, k)
        end
      end

      File.rm_rf!(dir)
    end)

    %{dir: dir, sock: sock, state: state}
  end

  # Answer one Runtime API command with `reply`, then close (as HAProxy does).
  defp serve_once(sock, reply) do
    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, sock}])
    test = self()

    spawn_link(fn ->
      {:ok, c} = :gen_tcp.accept(l, 5_000)
      {:ok, cmd} = :gen_tcp.recv(c, 0, 5_000)
      send(test, {:command, cmd})
      :ok = :gen_tcp.send(c, reply)
      :gen_tcp.close(c)
      :gen_tcp.close(l)
    end)
  end

  test "file model: the live dump replaces the state file", ctx do
    File.write!(ctx.state, dump([line("be_old", 1, "s1", "10.0.0.9", 2, 0)]))
    live = dump([line("be_app", 3, "s1", "10.0.0.5", 2, 0)])
    serve_once(ctx.sock, live)

    assert HAProxy.save_server_state() == :ok
    assert_receive {:command, "show servers state\n"}
    assert File.read!(ctx.state) == live
    refute File.exists?(ctx.state <> ".tmp")
  end

  test "static edge: the dump is merged, so a seeded slot survives", ctx do
    Application.put_env(:fusebox, :fusebox_static_edge, true)
    File.write!(ctx.state, dump([line("be_app", 1, "srv1", "10.0.0.5", 2, 0)]))
    serve_once(ctx.sock, dump([line("be_app", 1, "srv1", "0.0.0.0", 0, 5)]))

    assert HAProxy.save_server_state() == :ok
    assert File.read!(ctx.state) =~ "be_app 1 srv1 10.0.0.5"
  end

  test "no socket: an error, and the state file is left as it was", ctx do
    File.write!(ctx.state, "keep\n")

    assert {:error, _} = HAProxy.save_server_state()
    assert File.read!(ctx.state) == "keep\n"
    refute File.exists?(ctx.state <> ".tmp")
  end

  test "an empty answer is an error and changes nothing", ctx do
    File.write!(ctx.state, "keep\n")
    serve_once(ctx.sock, "")

    assert {:error, _} = HAProxy.save_server_state()
    assert File.read!(ctx.state) == "keep\n"
  end

  test "an answer that is not a state dump is an error and changes nothing", ctx do
    File.write!(ctx.state, "keep\n")
    serve_once(ctx.sock, "Permission denied\n\n")

    assert {:error, _} = HAProxy.save_server_state()
    assert File.read!(ctx.state) == "keep\n"
  end

  test "emits telemetry for a save and for a failure", ctx do
    ref = make_ref()
    test = self()

    :telemetry.attach_many(
      "b5194-#{inspect(ref)}",
      [[:fusebox, :haproxy, :server_state_saved], [:fusebox, :haproxy, :server_state_failed]],
      fn ev, _m, _md, _ -> send(test, {:ev, ev}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("b5194-#{inspect(ref)}") end)

    assert {:error, _} = HAProxy.save_server_state()
    assert_receive {:ev, [:fusebox, :haproxy, :server_state_failed]}

    serve_once(ctx.sock, dump([]))
    assert HAProxy.save_server_state() == :ok
    assert_receive {:ev, [:fusebox, :haproxy, :server_state_saved]}
  end
end
