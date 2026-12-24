defmodule Fusebox.DbCheckTest do
  use ExUnit.Case, async: false

  alias Fusebox.DbCheck

  @stub __MODULE__.Stub

  setup do
    Application.put_env(:fusebox, :dbcheck_req_options, plug: {Req.Test, @stub})
    on_exit(fn -> Application.delete_env(:fusebox, :dbcheck_req_options) end)
    :ok
  end

  defp stub(fun) do
    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      send(test_pid, {:request, conn.method, conn.request_path, conn.host, conn.port})
      fun.(conn)
    end)
  end

  defp json(conn, status, body), do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

  test "health/0 reads GET /health on loopback" do
    stub(&json(&1, 200, %{"mysql" => %{"member_state" => "ONLINE"}, "redis" => nil}))
    assert {:ok, %{"mysql" => %{"member_state" => "ONLINE"}}} = DbCheck.health()
    assert_received {:request, "GET", "/health", "127.0.0.1", 8011}
  end

  test "sentinel/0 reads GET /redis/sentinel" do
    stub(&json(&1, 200, %{"master" => "10.0.0.1:6380", "ckquorum_ok" => true}))
    assert {:ok, %{"ckquorum_ok" => true}} = DbCheck.sentinel()
    assert_received {:request, "GET", "/redis/sentinel", _, _}
  end

  test "promote_mysql/0 and failover_redis/0 POST" do
    stub(&json(&1, 200, %{"result" => "ok"}))
    assert {:ok, _} = DbCheck.promote_mysql()
    assert_received {:request, "POST", "/mysql/promote", _, _}
    assert {:ok, _} = DbCheck.failover_redis()
    assert_received {:request, "POST", "/redis/failover", _, _}
  end

  test "a refusal comes back with its status and body" do
    stub(&json(&1, 409, %{"error" => "weight_zero"}))
    assert {:error, {:http, 409, %{"error" => "weight_zero"}}} = DbCheck.promote_mysql()
  end

  test "nothing listening is :not_running" do
    Req.Test.stub(@stub, &Req.Test.transport_error(&1, :econnrefused))
    assert {:error, :not_running} = DbCheck.health()
  end

  test "emits telemetry per action" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:fusebox, :db_check, :health]])
    stub(&json(&1, 200, %{}))
    DbCheck.health()
    assert_received {[:fusebox, :db_check, :health], ^ref, _, %{result: :ok}}
  end
end
