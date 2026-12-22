defmodule Fusebox.RedactTest do
  @moduledoc """
  B-5166: a crashed VM.Instance printed its state, and with it the RPC's
  `bundle_map` (a project's secret values), into the log store. Secrets must
  never reach a crash report, a supervisor report or a shipped log line.
  """
  use ExUnit.Case, async: false

  alias Fusebox.Redact

  @canary "canary-s3cr3t-5166"

  describe "redact/1" do
    test "replaces sensitive values in keyword lists, maps and string keys" do
      term = [
        name: "space-a",
        bundle_map: %{"DB_PASSWORD" => @canary},
        env_content: "APP_KEY=#{@canary}\n",
        nested: %{"boot_token" => @canary, "memory" => 512}
      ]

      redacted = Redact.redact(term)

      refute inspect(redacted) =~ @canary
      assert redacted[:name] == "space-a"
      assert redacted[:bundle_map] == "[REDACTED]"
      assert redacted[:nested]["memory"] == 512
    end

    test "walks structs, tuples and lists" do
      state = %Fusebox.VM.Instance{name: "space-a", opts: [bundle_map: %{"K" => @canary}]}
      term = {:error, [state, {:ok, %{token: @canary}}]}

      redacted = Redact.redact(term)

      refute inspect(redacted) =~ @canary
      assert {:error, [%Fusebox.VM.Instance{name: "space-a"}, {:ok, %{token: _}}]} = redacted
    end

    test "leaves terms without secrets unchanged" do
      term = [name: "space-a", memory: 512, ip: {10, 0, 0, 2}, tags: ["a", "b"]]
      assert Redact.redact(term) == term
    end
  end

  describe "log filter" do
    test "is installed ahead of Elixir's translator" do
      ids = Keyword.keys(:logger.get_primary_config().filters)
      assert :fusebox_redact in ids

      assert Enum.find_index(ids, &(&1 == :fusebox_redact)) <
               Enum.find_index(ids, &(&1 == :logger_translator))
    end

    test "redacts a GenServer crash report" do
      event = %{
        level: :error,
        meta: %{domain: [:otp]},
        msg:
          {:report,
           %{
             label: {:gen_server, :terminate},
             report: %{
               name: :vm,
               last_message: {:continue, :configure},
               state: %Fusebox.VM.Instance{opts: [bundle_map: %{"DB_PASSWORD" => @canary}]},
               reason: {:badmatch, {:error, "Device does not exist"}}
             }
           }}
      }

      filtered = Redact.log_filter(event, [])

      refute inspect(filtered) =~ @canary
      assert inspect(filtered) =~ "Device does not exist"
    end

    test "redacts format arguments" do
      event = %{level: :error, meta: %{}, msg: {~c"~p", [[env_content: @canary]]}}
      refute inspect(Redact.log_filter(event, [])) =~ @canary
    end
  end

  defmodule Holder do
    use GenServer, restart: :temporary

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def init(opts), do: {:ok, %{opts: opts}}
    def handle_cast(:crash, state), do: raise("boom: tap missing for #{state.opts[:name]}")
  end

  defmodule CaptureHandler do
    def log(event, %{config: %{pid: pid}}), do: send(pid, {:logged, event})
  end

  test "a real crash under a supervisor ships no secret to any handler" do
    :ok = :logger.add_handler(:b5166_capture, CaptureHandler, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(:b5166_capture) end)

    {:ok, sup} = DynamicSupervisor.start_link(strategy: :one_for_one)

    {:ok, pid} =
      DynamicSupervisor.start_child(
        sup,
        {Holder, [name: "space-a", bundle_map: %{"DB_PASSWORD" => @canary}]}
      )

    ref = Process.monitor(pid)

    ExUnit.CaptureLog.capture_log(fn ->
      GenServer.cast(pid, :crash)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      Process.sleep(100)
    end)

    events = collect_events([])
    crash = Enum.filter(events, &(inspect(&1) =~ "boom: tap missing"))

    assert crash != [], "the crash itself must still be logged"
    refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ @canary
  end

  defp collect_events(acc) do
    receive do
      {:logged, event} -> collect_events([event | acc])
    after
      200 -> acc
    end
  end
end
