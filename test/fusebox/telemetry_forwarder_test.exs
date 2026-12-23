defmodule Fusebox.TelemetryForwarderTest do
  use ExUnit.Case, async: true

  alias Fusebox.TelemetryForwarder

  describe "serialize_metadata/1 (wire contract with ops_center TelemetryHandler)" do
    test "lists survive as JSON arrays, element-wise serialized" do
      # The B-094 regression: peers_ok_nodes fell through to inspect/1 and
      # arrived as the string "[\"fusebox@10.0.1.1\"]" — peer presence was
      # silently dropped on the ops_center side (2026-06-07).
      out =
        TelemetryForwarder.serialize_metadata(%{
          peers_ok_nodes: [:"fusebox@10.0.1.1", "fusebox@10.0.2.1"]
        })

      assert out["peers_ok_nodes"] == ["fusebox@10.0.1.1", "fusebox@10.0.2.1"]
    end

    test "scalars, atoms and DateTimes keep their existing encodings" do
      dt = ~U[2026-06-07 03:36:00Z]

      out =
        TelemetryForwarder.serialize_metadata(%{
          node: :"fusebox@10.0.2.1",
          artifact_hash: "827bccfb",
          cut_at: dt,
          count: 3,
          ok: true
        })

      assert out["node"] == "fusebox@10.0.2.1"
      assert out["artifact_hash"] == "827bccfb"
      assert out["cut_at"] == DateTime.to_iso8601(dt)
      assert out["count"] == 3
      # NOTE: booleans are atoms, so the is_atom clause stringifies them —
      # long-standing wire behavior consumers already tolerate; documented,
      # not endorsed.
      assert out["ok"] == "true"
      assert is_binary(out["emitted_at"])
    end

    test "unencodable values still degrade via inspect (never crash the flush)" do
      out = TelemetryForwarder.serialize_metadata(%{pid: self()})
      assert is_binary(out["pid"])
    end
  end
end

defmodule Fusebox.TelemetryForwarderMissingTokenTest do
  # A destination without a token is a misconfiguration, not local dev: skip
  # the flush, but say so once rather than staying silent (or warning per flush).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Fusebox.TelemetryForwarder

  setup do
    previous =
      Map.new([:ops_center_url, :internal_api_token], &{&1, Application.get_env(:fusebox, &1)})

    Application.put_env(:fusebox, :ops_center_url, "http://192.0.2.1:4000")
    Application.put_env(:fusebox, :internal_api_token, "")
    Fusebox.InternalToken.reset_warning()

    on_exit(fn ->
      for {key, value} <- previous do
        if is_nil(value),
          do: Application.delete_env(:fusebox, key),
          else: Application.put_env(:fusebox, key, value)
      end
    end)

    :ok
  end

  defp flush_one_event do
    TelemetryForwarder.handle_telemetry([:fusebox, :vm, :stop], %{count: 1}, %{}, nil)
    send(Process.whereis(TelemetryForwarder), :flush)
    :sys.get_state(TelemetryForwarder)
  end

  test "a flush without a token logs one warning across flushes" do
    log =
      capture_log(fn ->
        flush_one_event()
        flush_one_event()
      end)

    assert length(Regex.scan(~r/no internal API token/, log)) == 1
  end
end
