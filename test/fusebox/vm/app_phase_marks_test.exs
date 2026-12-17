defmodule Fusebox.VM.AppPhaseMarksTest do
  @moduledoc """
  B-445 §C9: the shell/Elixir marker contract inside `restart_app`.

  `start_app` measured p50 121.7s on 2026-07-28 — ~85% of `swap_start_new`,
  itself ~85-90% of a whole swap — and it is BIMODAL: ~39s or ~122s, nothing
  between, tracking neither project nor host. The ~83s delta is what these
  spans exist to name.

  The marker format is a contract between the shell string in `restart_cmd`
  and `parse_marks/1`. A silent drift on either side produces *no spans*, which
  looks exactly like "start_app has no internal phases" — the same
  silence-reads-as-success failure that made §A necessary in the first place.
  So the emitted command is asserted directly, not just the parser.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM

  describe "parse_marks/1" do
    test "extracts phase -> uptime seconds" do
      out = """
      __FBMARK__ begin 1234.56
      some unrelated output
      __FBMARK__ stopped 1240.10
      __FBMARK__ stable 1300.00
      """

      assert %{"begin" => 1234.56, "stopped" => 1240.10, "stable" => 1300.00} =
               VM.parse_marks(out)
    end

    test "ignores malformed, partial and non-marker lines" do
      out = """
      __FBMARK__ begin notanumber
      __FBMARK__ onlyphase
      __FBMARK__
      regular log line
      __FBMARK__ stopped 10.5
      """

      assert VM.parse_marks(out) == %{"stopped" => 10.5}
    end

    test "nil or empty stdout yields no marks rather than raising" do
      assert VM.parse_marks(nil) == %{}
      assert VM.parse_marks("") == %{}
    end
  end

  describe "spans_from_marks/1" do
    test "a full run decomposes into every phase" do
      marks = %{
        "begin" => 100.0,
        "stopped" => 110.0,
        "migrated" => 150.0,
        "migrate_settled" => 159.0,
        "daemon_spawned" => 160.0,
        "beam_appeared" => 205.0,
        "stable" => 213.0
      }

      assert VM.spans_from_marks(marks) == [
               {:app_stop_sweep, 10_000},
               {:app_migrate, 40_000},
               {:app_migrate_settle, 9_000},
               {:app_daemon_spawn, 1_000},
               {:app_beam_appear, 45_000},
               {:app_stability, 8_000}
             ]
    end

    test "a release with no bin/migrate collapses rather than leaving a hole" do
      # No `migrated`/`migrate_settled` marks — app_daemon_spawn must then be
      # measured straight from `stopped`, not silently dropped.
      marks = %{
        "begin" => 0.0,
        "stopped" => 12.0,
        "daemon_spawned" => 13.0,
        "beam_appeared" => 20.0,
        "stable" => 28.0
      }

      assert VM.spans_from_marks(marks) == [
               {:app_stop_sweep, 12_000},
               {:app_daemon_spawn, 1_000},
               {:app_beam_appear, 7_000},
               {:app_stability, 8_000}
             ]
    end

    test "a run that died partway still contributes the phases it reached" do
      marks = %{"begin" => 0.0, "stopped" => 9.0, "daemon_spawned" => 10.0}

      assert VM.spans_from_marks(marks) == [
               {:app_stop_sweep, 9_000},
               {:app_daemon_spawn, 1_000}
             ]
    end

    test "fewer than two marks yields nothing" do
      assert VM.spans_from_marks(%{}) == []
      assert VM.spans_from_marks(%{"begin" => 1.0}) == []
    end

    test "a backwards delta is dropped rather than reported as a negative span" do
      marks = %{"begin" => 100.0, "stopped" => 90.0, "daemon_spawned" => 95.0}
      spans = VM.spans_from_marks(marks)

      refute Enum.any?(spans, fn {_name, ms} -> ms < 0 end)
      refute Enum.any?(spans, fn {name, _ms} -> name == :app_stop_sweep end)
    end
  end

  describe "the shell half of the contract" do
    # If the shell side stops emitting, parse_marks/1 keeps passing while prod
    # records nothing — silence that reads as "start_app has no phases".

    test "the helper emits a line parse_marks/1 can actually read" do
      # Round-trip the two halves against each other rather than asserting a
      # literal on either side.
      helper = VM.mark_helper_sh()
      assert helper =~ "/proc/uptime"

      [_, prefix] = Regex.run(~r/echo "(\S+) \$1/, helper)
      assert VM.parse_marks("#{prefix} stopped 42.5") == %{"stopped" => 42.5}
    end

    test "markers go to stdout, never stderr" do
      # stderr is surfaced into last_swap_error; markers there would pollute
      # every control-plane failure message.
      refute VM.mark_helper_sh() =~ ">&2"
    end

    test "every boundary the parser can name is emitted by restart_cmd" do
      source = File.read!("lib/fusebox/vm.ex")

      for phase <- ~w(begin stopped migrated migrate_settled daemon_spawned beam_appeared stable) do
        assert source =~ "__m #{phase};",
               "restart_cmd no longer emits the `#{phase}` marker — spans will silently stop"
      end
    end

    test "the helper is composed before the first marker call" do
      source = File.read!("lib/fusebox/vm.ex")
      {helper_at, _} = :binary.match(source, "mark_helper_sh() <>")
      {first_use_at, _} = :binary.match(source, "__m begin;")

      assert helper_at < first_use_at,
             "`__m` must be defined before it is called or every marker line is a shell error"
    end
  end

  describe "B-445 migrate gating" do
    # Whether a deploy runs migrations is a CORRECTNESS property, not a
    # performance one: skipping when the schema is not actually migrated boots
    # the app against the wrong database. So the emitted shell is asserted
    # directly, both ways.

    test "run_migrations? true emits the real migrate guard" do
      assert VM.migrate_block(true, "wiki") == "if [ -f /opt/app/bin/migrate ]; then "
    end

    test "run_migrations? false emits a guard that can never be true" do
      block = VM.migrate_block(false, "wiki")
      assert block =~ "if [ 1 = 0 ]; then "
      # …and says why, on stderr, so a skipped migrate is never silent.
      assert block =~ "skipping migrate"
      assert block =~ "B-445"
    end

    test "both variants open exactly one `if`, so the shared `fi;` still balances" do
      # The block is concatenated ahead of a body that ends in `fi;`. If the
      # skip variant omitted the `if` the whole restart command would be a
      # syntax error — and it would fail at RUNTIME, on a production VM.
      for flag <- [true, false] do
        block = VM.migrate_block(flag, "wiki")

        assert block |> String.split("if ") |> length() == 2,
               "expected exactly one `if` for #{flag}"

        assert String.ends_with?(block, "; then ")
      end
    end

    test "the skip variant keeps the migrate body unreachable but syntactically intact" do
      # `sh -n` parses without executing. Build a minimal harness mirroring the
      # real shape: <block> <body> fi;
      script = VM.migrate_block(false, "wiki") <> " echo body; " <> "fi; echo after"
      {out, code} = System.cmd("sh", ["-n", "-c", script], stderr_to_stdout: true)
      assert code == 0, "skip variant produced unparseable shell: #{out}"
    end

    test "the run variant is also syntactically intact" do
      script = VM.migrate_block(true, "wiki") <> " echo body; " <> "fi; echo after"
      {out, code} = System.cmd("sh", ["-n", "-c", script], stderr_to_stdout: true)
      assert code == 0, "run variant produced unparseable shell: #{out}"
    end
  end

  describe "B-912 heart respawn-grace gating" do
    # The whole point of the gate is that the answer VARIES with the data. A
    # test that only asserts the emitted text would pass just as happily if the
    # probe were wired to a constant — which is the §C9 failure mode (a gate
    # that shipped inert and skipped nothing for 4 h while every test passed).
    # So these run the REAL emitted fragments through a real /bin/sh and assert
    # the wall-clock differs.

    @grace_secs 3

    defp run_grace(probe_result) do
      # `probe_result` stands in for what heart_probe_sh/1 would have found. We
      # substitute the pgrep with a trivially controllable command so the test
      # does not depend on a `heart` process existing on the CI box, but the
      # SHAPE under test — the `if [ "$var" = 1 ]` conditional emitted by
      # heart_grace_sh/2 — is the real production string, unmodified.
      probe =
        VM.heart_probe_sh("had_heart")
        |> String.replace("pgrep -x heart >/dev/null 2>&1", probe_result)

      script = probe <> VM.heart_grace_sh("had_heart", @grace_secs) <> "echo done"

      {us, {out, code}} =
        :timer.tc(fn -> System.cmd("sh", ["-c", script], stderr_to_stdout: true) end)

      assert code == 0, "grace fragment failed: #{out}"
      div(us, 1_000)
    end

    test "a heart present at entry still pays the full grace window" do
      assert run_grace("true") >= @grace_secs * 1_000,
             "the respawn-grace was skipped while a heart was present — " <>
               "an in-flight HEART_COMMAND child can now surface after the sweep " <>
               "and race the daemon (2026-05-11 phantom-respawn)"
    end

    test "no heart at entry skips the grace window entirely" do
      assert run_grace("false") < @grace_secs * 1_000,
             "the respawn-grace is still unconditional — B-912 saved nothing"
    end

    test "the probe is emitted before anything that could kill the heart" do
      # Sampling after the stop/pkill would make the answer constantly "no",
      # which is the same inert-gate failure from the other direction: it would
      # LOOK like a win while silently removing the guard.
      source = File.read!("lib/fusebox/vm.ex")

      {probe_at, _} = :binary.match(source, ~s|heart_probe_sh("had_heart")|)
      {stop_at, _} = :binary.match(source, "timeout 10 /opt/app/bin/")

      assert probe_at < stop_at,
             "heart_probe_sh must be emitted before `release stop`, or it always reads 0"

      {probe_m_at, _} = :binary.match(source, ~s|heart_probe_sh("had_heart_m")|)
      {grace_m_at, _} = :binary.match(source, ~s|heart_grace_sh("had_heart_m"|)

      assert probe_m_at < grace_m_at,
             "the migrate-side probe must precede the wait it gates"
    end

    test "both gated waits keep the restart command parseable" do
      script =
        VM.heart_probe_sh("had_heart") <>
          VM.heart_grace_sh("had_heart", 5) <> "echo after"

      {out, code} = System.cmd("sh", ["-n", "-c", script], stderr_to_stdout: true)
      assert code == 0, "gated grace produced unparseable shell: #{out}"
    end
  end
end
