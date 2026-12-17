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
