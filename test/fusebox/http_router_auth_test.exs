defmodule Fusebox.HttpRouterAuthTest do
  @moduledoc """
  B-1460: the fc-bridge listener must not let one guest signal for another VM,
  read another VM's serial log, or inject host security events.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Fusebox.HttpRouter

  setup do
    Application.put_env(:fusebox, :http_vm_ip_resolver, fn
      "wiki" -> {:ok, "10.1.4.5"}
      _ -> {:error, :not_found}
    end)

    on_exit(fn -> Application.delete_env(:fusebox, :http_vm_ip_resolver) end)
    :ok
  end

  defp from(conn, ip), do: %{conn | remote_ip: ip}

  test "readiness routes reject a caller that is not that VM" do
    guest = {10, 1, 4, 9}

    for path <- ["/ready/wiki", "/app-ready/wiki", "/api/v1/vms/wiki/ready"] do
      conn = from(conn(:post, path), guest) |> HttpRouter.call([])
      assert conn.status == 403, "#{path} should reject a different VM"
      assert conn.halted
    end
  end

  test "readiness rejects an unknown VM name even from a known guest IP" do
    conn = from(conn(:post, "/ready/other-vm"), {10, 1, 4, 5}) |> HttpRouter.call([])
    assert conn.status == 403
  end

  test "an IPv4-mapped caller is compared as the same VM address" do
    # {0,0,0,0,0,0xffff,hi,lo} represents 10.1.4.5
    conn =
      from(conn(:post, "/ready/wiki"), {0, 0, 0, 0, 0, 0xFFFF, 0x0A01, 0x0405})
      |> HttpRouter.call([])

    assert conn.status == 200
  end

  test "the correct VM's readiness signal still succeeds on all three routes" do
    owner = {10, 1, 4, 5}

    for path <- ["/ready/wiki", "/app-ready/wiki", "/api/v1/vms/wiki/ready"] do
      conn = from(conn(:post, path), owner) |> HttpRouter.call([])
      assert conn.status == 200, "#{path} should accept the VM itself"
      refute conn.halted
    end
  end

  test "guest sources cannot inject Falco events or read serial logs" do
    guest = {10, 1, 4, 9}

    falco =
      from(conn(:post, "/falco/events", ~s({"rule":"x","output":"y"})), guest)
      |> HttpRouter.call([])

    assert falco.status == 403
    assert falco.halted

    logs = from(conn(:get, "/logs/wiki/stream"), guest) |> HttpRouter.call([])
    assert logs.status == 403
    assert logs.halted
  end

  test "a host-local Falco event is still ingested" do
    conn =
      from(
        conn(:post, "/falco/events", ~s({"rule":"test","priority":"Info","output":"test"})),
        {127, 0, 0, 1}
      )
      |> HttpRouter.call([])

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["ingested"] == 1
  end

  test "guest sources cannot read /ping or /metrics" do
    guest = {192, 0, 2, 9}

    for path <- ["/ping", "/metrics"] do
      conn = from(conn(:get, path), guest) |> HttpRouter.call([])
      assert conn.status == 403, "#{path} should reject a guest"
      assert conn.halted
      refute conn.resp_body =~ to_string(node())
    end
  end

  test "/ping and /metrics still answer host sources" do
    ping = from(conn(:get, "/ping"), {127, 0, 0, 1}) |> HttpRouter.call([])
    assert ping.status == 200

    metrics = from(conn(:get, "/metrics"), {127, 0, 0, 1}) |> HttpRouter.call([])
    assert metrics.status == 200
    refute metrics.resp_body =~ "wiki"
  end
end
