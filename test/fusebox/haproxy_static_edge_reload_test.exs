defmodule Fusebox.HAProxyStaticEdgeReloadTest do
  @moduledoc """
  B-605/B-612/B-613 real-reload harness — the gate the 2026-07-14 canary lacked.
  `ansible … --check` validated config RENDERING; the blocker bugs lived in RUNTIME
  reload + socket behaviour, which only a real `haproxy` + socket exercises.

  It spins up a throwaway master-worker haproxy over a tmp Unix socket with a
  `be_test` `server-template … disabled` pool and asserts the VALIDATED static-edge
  model (confirmed live on HAProxy 3.2.9, host5, 2026-07-14):

    * **B-612** — a `disabled` server-template slot dumps op=0/admin=5 (FMAINT|CMAINT)
      when FREE and op=2/admin=4 (CMAINT only) when SERVING, so `parse_server_line`
      must key free-detection on FMAINT (0x01), not the config-maint CMAINT (0x04)
      that persists for the slot's life. A free slot parses `:maint`; a serving
      slot parses `:up`.
    * **socket-fill (the real membership path)** — `HAProxyRuntime.sync_slots`
      brings a free slot UP by `set server addr` + `set server state ready` (a cold
      state-file seed CANNOT un-disable a slot on 3.2.9 — that path was abandoned).
    * **B-613** — `HAProxy.merge_state_dump` lets a socket-filled slot SURVIVE a
      reload (the ops_center pump's periodic assemble) instead of resetting empty.

  Opt-in — excluded by default (dev laptops have no haproxy):

      mix test --include haproxy_integration test/fusebox/haproxy_static_edge_reload_test.exs

  Run it GREEN on a host with haproxy (the canary) BEFORE flipping any live
  static-edge toggle.
  """
  use ExUnit.Case, async: false

  @moduletag :haproxy_integration

  alias Fusebox.{HAProxy, HAProxyRuntime}

  @pool 3

  setup do
    haproxy = System.find_executable("haproxy") || flunk("haproxy not on PATH")

    dir = Path.join(System.tmp_dir!(), "fb_haproxy_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o755)
    sock = Path.join(dir, "haproxy.sock")
    state = Path.join(dir, "server-state")
    pidfile = Path.join(dir, "haproxy.pid")

    {:ok, lsock} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, target_port} = :inet.port(lsock)
    acceptor = spawn_link(fn -> accept_loop(lsock) end)

    cfg = Path.join(dir, "haproxy.cfg")

    # `server-state-file` is a GLOBAL keyword; `load-server-state-from-file` is a
    # defaults/backend keyword (a 3.2.9 gotcha the harness caught).
    File.write!(cfg, """
    global
        stats socket #{sock} mode 666 level admin
        server-state-file #{state}

    defaults
        mode tcp
        load-server-state-from-file global
        timeout connect 1s
        timeout client 3s
        timeout server 3s
        default-server inter 200ms rise 1 fall 2

    backend be_test
        server-template srv 1-#{@pool} 0.0.0.0:1 check disabled
    """)

    File.write!(state, "1\n")

    prev_sock = Application.get_env(:fusebox, :haproxy_runtime_socket)
    Application.put_env(:fusebox, :haproxy_runtime_socket, sock)

    {out, code} =
      System.cmd(haproxy, ["-W", "-D", "-f", cfg, "-p", pidfile], stderr_to_stdout: true)

    assert code == 0, "haproxy failed to start: #{out}"
    ctx = %{sock: sock, state: state, pidfile: pidfile, target_port: target_port}
    assert wait_socket(sock), "haproxy socket never came up"

    on_exit(fn ->
      if prev_sock,
        do: Application.put_env(:fusebox, :haproxy_runtime_socket, prev_sock),
        else: Application.delete_env(:fusebox, :haproxy_runtime_socket)

      kill_haproxy(pidfile)
      Process.exit(acceptor, :kill)
      :gen_tcp.close(lsock)
      File.rm_rf(dir)
    end)

    ctx
  end

  test "B-612: a fresh disabled pool parses every slot :maint (FREE)" do
    {:ok, slots} = HAProxyRuntime.list_servers("be_test")
    assert length(slots) == @pool

    assert Enum.all?(slots, &(&1.state == :maint)),
           "free disabled slots must parse :maint: #{inspect(slots)}"
  end

  test "socket-fill: sync_slots brings a disabled slot UP; it then parses :up not :maint", ctx do
    # the real membership path — assign a live IP to a free slot over the socket.
    assert HAProxyRuntime.sync_slots("be_test", ["127.0.0.1"], ctx.target_port) == :ok

    slots = await(fn slots -> Enum.any?(slots, &(&1.name == "srv1" and &1.state == :up)) end)
    srv1 = Enum.find(slots, &(&1.name == "srv1"))
    assert srv1.state == :up, "sync_slots did not bring srv1 UP: #{inspect(slots)}"
    assert srv1.addr == "127.0.0.1"
    # the serving slot keeps CMAINT but must NOT read as free (B-612 FMAINT rule).
    refute srv1.state == :maint
  end

  test "B-613: a socket-filled slot SURVIVES a reload via merge_state_dump", ctx do
    assert HAProxyRuntime.sync_slots("be_test", ["127.0.0.1"], ctx.target_port) == :ok
    await(fn slots -> Enum.any?(slots, &(&1.name == "srv1" and &1.state == :up)) end)

    # pre-reload merge dump (what dump_server_state does under static edge), reload.
    {:ok, live} = HAProxyRuntime.exec("show servers state")
    File.write!(ctx.state, HAProxy.merge_state_dump(live, File.read!(ctx.state)))
    reload(ctx)

    slots = await(fn slots -> Enum.any?(slots, &(&1.name == "srv1" and &1.state == :up)) end)

    assert Enum.find(slots, &(&1.name == "srv1")).state == :up,
           "slot reset to empty on reload — merge_state_dump did not preserve it: #{inspect(slots)}"

    # and again — the pump reloads repeatedly; must not regress.
    {:ok, live2} = HAProxyRuntime.exec("show servers state")
    File.write!(ctx.state, HAProxy.merge_state_dump(live2, File.read!(ctx.state)))
    reload(ctx)

    slots2 = await(fn slots -> Enum.any?(slots, &(&1.name == "srv1" and &1.state == :up)) end)
    assert Enum.find(slots2, &(&1.name == "srv1")).state == :up, "regressed on the second reload"
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp reload(ctx) do
    pid = ctx.pidfile |> File.read!() |> String.split() |> List.first() |> String.trim()
    {_out, 0} = System.cmd("kill", ["-USR2", pid])
    assert wait_socket(ctx.sock), "socket gap after reload"
  end

  defp kill_haproxy(pidfile) do
    case File.read(pidfile) do
      {:ok, body} ->
        for pid <- String.split(body, "\n", trim: true), do: System.cmd("kill", ["-TERM", pid])

      _ ->
        :ok
    end
  end

  defp wait_socket(sock, tries \\ 100) do
    cond do
      tries <= 0 -> false
      File.exists?(sock) and HAProxyRuntime.available?() -> true
      true -> Process.sleep(50) && wait_socket(sock, tries - 1)
    end
  end

  defp await(pred, tries \\ 100) do
    case HAProxyRuntime.list_servers("be_test") do
      {:ok, slots} when tries > 0 ->
        if pred.(slots), do: slots, else: Process.sleep(50) && await(pred, tries - 1)

      {:ok, slots} ->
        slots

      _ ->
        Process.sleep(50)
        if tries > 0, do: await(pred, tries - 1), else: flunk("no slots from be_test")
    end
  end

  defp accept_loop(lsock) do
    case :gen_tcp.accept(lsock, 500) do
      {:ok, conn} ->
        :gen_tcp.close(conn)
        accept_loop(lsock)

      {:error, :timeout} ->
        accept_loop(lsock)

      {:error, _} ->
        :ok
    end
  end
end
