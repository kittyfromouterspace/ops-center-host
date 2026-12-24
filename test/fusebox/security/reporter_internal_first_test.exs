defmodule Fusebox.Security.ReporterInternalFirstTest do
  @moduledoc """
  B-40: security events and the artifact inventory go to an internal
  ops_center URL first. The configured public URL is only the last resort,
  so a host's report doesn't leave over the internet and come back to the edge.
  """
  use ExUnit.Case, async: false

  alias Fusebox.Security.{Event, Reporter}

  defmodule Sink do
    @moduledoc false
    def init(parent), do: parent

    def call(conn, parent) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:posted, conn.request_path, body})
      Plug.Conn.send_resp(conn, 202, "{}")
    end
  end

  setup do
    {:ok, server} =
      Bandit.start_link(plug: {Sink, self()}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    prev =
      Map.new(
        [:ops_center_url, :internal_api_token, :internal_ops_center_urls],
        &{&1, Application.get_env(:fusebox, &1)}
      )

    # A configured URL nothing listens on: reaching it would fail the test.
    Application.put_env(:fusebox, :ops_center_url, "http://127.0.0.1:9")
    Application.put_env(:fusebox, :internal_api_token, "a-token-for-tests")

    Application.put_env(:fusebox, :internal_ops_center_urls, fn path ->
      ["http://127.0.0.1:#{port}#{path}"]
    end)

    on_exit(fn ->
      for {k, v} <- prev,
          do:
            if(is_nil(v),
              do: Application.delete_env(:fusebox, k),
              else: Application.put_env(:fusebox, k, v)
            )
    end)

    :ok
  end

  test "a security batch reaches the internal URL" do
    event = %Event{
      source: :process_scan,
      severity: :info,
      rule: "test-rule",
      message: "test output",
      host: "host-a",
      timestamp: DateTime.utc_now()
    }

    assert :ok == Reporter.send_batch([event])
    assert_received {:posted, "/api/internal/security/events", _}
  end

  test "the artifact inventory reaches the internal URL" do
    assert :ok == Reporter.send_inventory([%{"hash" => "abc"}])
    assert_received {:posted, "/api/internal/artifacts/inventory", _}
  end
end
