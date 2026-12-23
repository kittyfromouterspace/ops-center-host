defmodule Fusebox.Security.ReporterMissingTokenTest do
  # A missing internal API token must not send `Bearer ` to OpsCenter: skip
  # the request and say so once, not on every batch.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fusebox.Security.{Event, Reporter}

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    previous =
      Map.new([:ops_center_url, :internal_api_token], &{&1, Application.get_env(:fusebox, &1)})

    Application.put_env(:fusebox, :ops_center_url, "http://127.0.0.1:#{port}")
    Application.put_env(:fusebox, :internal_api_token, "")
    Fusebox.InternalToken.reset_warning()

    on_exit(fn ->
      :gen_tcp.close(listener)

      for {key, value} <- previous do
        if is_nil(value),
          do: Application.delete_env(:fusebox, key),
          else: Application.put_env(:fusebox, key, value)
      end
    end)

    %{listener: listener}
  end

  test "send_batch skips the request and warns once", %{listener: listener} do
    event = %Event{
      source: :process_scan,
      severity: :info,
      rule: "test-rule",
      message: "test output",
      host: "host-a",
      timestamp: DateTime.utc_now()
    }

    log =
      capture_log(fn ->
        assert Reporter.send_batch([event]) == {:error, :missing_token}
        assert Reporter.send_batch([event]) == {:error, :missing_token}
      end)

    assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
    assert length(Regex.scan(~r/no internal API token/, log)) == 1
  end

  test "send_inventory skips the request", %{listener: listener} do
    capture_log(fn ->
      assert Reporter.send_inventory([%{"path" => "/x"}]) == {:error, :missing_token}
    end)

    assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
  end
end
