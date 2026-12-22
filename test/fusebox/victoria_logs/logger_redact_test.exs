defmodule Fusebox.VictoriaLogs.LoggerRedactTest do
  @moduledoc """
  B-5166: the VictoriaLogs handler shipped `inspect(report)` for crash
  reports. Elixir keeps the raw report next to its translation, so the raw
  GenServer state (with the RPC's `bundle_map`) reached the log store.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VictoriaLogs.Logger, as: VLLogger

  @canary "canary-s3cr3t-5166"

  test "a translated report ships the translation, not the raw report" do
    report = %{
      label: {:gen_server, :terminate},
      report: %{state: %{opts: [bundle_map: %{"DB_PASSWORD" => @canary}]}},
      elixir_translation: "GenServer terminating: boom"
    }

    entry = VLLogger.build_entry(:error, {:report, report}, %{})

    assert entry["_msg"] == "GenServer terminating: boom"
  end

  test "an untranslated report is redacted" do
    entry =
      VLLogger.build_entry(:error, {:report, %{state: [bundle_map: %{"K" => @canary}]}}, %{})

    refute entry["_msg"] =~ @canary
  end

  test "format arguments and shipped metadata are redacted" do
    entry =
      VLLogger.build_entry(
        :error,
        {~c"~p", [[env_content: @canary]]},
        %{reason: {:error, [boot_token: @canary]}}
      )

    refute inspect(entry) =~ @canary
  end
end
