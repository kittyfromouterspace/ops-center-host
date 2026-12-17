defmodule Fusebox.VictoriaLogs.LoggerMetadataTest do
  @moduledoc "B-1740: shipped lines carry the project, and odd metadata never crashes the handler."
  use ExUnit.Case, async: true

  alias Fusebox.VictoriaLogs.Logger, as: VL

  test "the project and server ship with the line" do
    entry =
      VL.maybe_add_metadata(%{}, %{slug: "worker_app", server: "host7", vm: "worker-app-a71c"})

    assert entry["slug"] == "worker_app"
    assert entry["server"] == "host7"
    assert entry["vm"] == "worker-app-a71c"
  end

  test "non-string values are rendered, never raised on" do
    entry =
      VL.maybe_add_metadata(%{}, %{
        reason: {:error, {:quiesce_timeout, %{a: 1}}},
        exit_code: 1,
        error: ["nested", :list],
        ignored_key: self()
      })

    assert entry["reason"] =~ "quiesce_timeout"
    assert entry["exit_code"] == "1"
    assert entry["error"] =~ "nested"
    refute Map.has_key?(entry, "ignored_key")
  end
end
