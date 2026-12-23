defmodule Fusebox.Security.ReporterMissingUrlTest do
  # With no OpsCenter URL configured the reporter must not invent one. It
  # used to fall back to a hard-coded private address (dead code, since ""
  # is truthy, so the request went to a relative URL instead). Now it skips
  # the request and returns {:error, :missing_url}.
  use ExUnit.Case, async: false

  alias Fusebox.Security.{Event, Reporter}

  @envs ~w(OPS_CENTER_URL OPS_CENTER_HEARTBEAT_URL)

  setup do
    previous_app =
      Map.new([:ops_center_url, :internal_api_token], &{&1, Application.get_env(:fusebox, &1)})

    previous_env = Map.new(@envs, &{&1, System.get_env(&1)})

    Application.delete_env(:fusebox, :ops_center_url)
    Application.put_env(:fusebox, :internal_api_token, "a-token-for-tests")
    Enum.each(@envs, &System.delete_env/1)

    on_exit(fn ->
      for {key, value} <- previous_app do
        if is_nil(value),
          do: Application.delete_env(:fusebox, key),
          else: Application.put_env(:fusebox, key, value)
      end

      for {key, value} <- previous_env,
          do: if(value, do: System.put_env(key, value), else: System.delete_env(key))
    end)
  end

  defp event do
    %Event{
      source: :process_scan,
      severity: :info,
      rule: "test-rule",
      message: "test output",
      host: "host-a",
      timestamp: DateTime.utc_now()
    }
  end

  test "send_batch without a configured URL sends nothing" do
    assert Reporter.send_batch([event()]) == {:error, :missing_url}
  end

  test "send_inventory without a configured URL sends nothing" do
    assert Reporter.send_inventory([%{"sha" => "x"}]) == {:error, :missing_url}
  end

  test "no address is hard-coded as a fallback" do
    source = File.read!(Path.expand("../../../lib/fusebox/security/reporter.ex", __DIR__))
    refute source =~ ~r/"https?:\/\/\d+\.\d+\.\d+\.\d+/
  end
end
