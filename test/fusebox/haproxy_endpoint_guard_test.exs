defmodule Fusebox.HAProxyEndpointGuardTest do
  use ExUnit.Case, async: true

  alias Fusebox.HAProxy

  # 2026-07-09: a swap converge merged a peer slot whose Runtime-API port was
  # `-` (→ 0), producing the URL `http://ip:0`. build_service_config rendered
  # `server s5 ip:0`, which HAProxy rejects as a FATAL config ("neither service
  # port nor check port"). One bad backend then wedged EVERY reload on the host
  # → my_app swap stall + fleet-wide stale-backend 503. The renderer must be
  # a backstop: never emit an invalid `server` line, whatever the upstream.

  @health %{path: "/health", interval: "5s", timeout: "3s"}

  test "renders valid host:port servers unchanged" do
    cfg =
      HAProxy.build_service_config(
        "my_app",
        ["http://172.20.4.65:4000", "http://172.20.5.43:4000"],
        ["myapp.com"],
        @health
      )

    assert cfg =~ "server s4 172.20.4.65:4000"
    assert cfg =~ "server s5 172.20.5.43:4000"
  end

  test "drops a :0-port endpoint instead of emitting a fatal `addr:0` line" do
    cfg =
      HAProxy.build_service_config(
        "my_app",
        ["http://172.20.5.43:0", "http://172.20.4.65:4000"],
        ["myapp.com"],
        @health
      )

    # The good server survives; the invalid one is gone (no `:0`, no fatal line).
    assert cfg =~ "172.20.4.65:4000"
    refute cfg =~ ":0"
    refute cfg =~ "172.20.5.43"
  end

  test "drops an endpoint with no host instead of emitting a portless line" do
    cfg =
      HAProxy.build_service_config(
        "my_app",
        ["http://:4000", "http://172.20.4.65:4000"],
        ["myapp.com"],
        @health
      )

    assert cfg =~ "172.20.4.65:4000"
    # exactly one server line survives
    assert cfg |> String.split("\n") |> Enum.count(&String.contains?(&1, "    server ")) == 1
  end

  test "a backend whose only server is invalid renders zero server lines (empty-guard then protects it)" do
    cfg =
      HAProxy.build_service_config(
        "my_app",
        ["http://172.20.5.43:0"],
        ["myapp.com"],
        @health
      )

    refute cfg =~ "    server "
    # still a well-formed backend block — the register_service empty-guard is
    # what refuses to overwrite a live backend with this serverless snippet.
    assert cfg =~ "backend be_my_app"
  end
end
