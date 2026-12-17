defmodule Fusebox.VM.FinalDiagnosticTest do
  @moduledoc """
  B-611: the pure helpers behind the pre-stop final-diagnostic grab —
  `console_tail/2` (bounded, seek-based, fail-soft) and `render_diagnostic/3`.
  The capture itself (File IO + Logger + cgroup read) is fail-soft glue and not
  exercised here.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.Instance

  defp tmp_write(content) do
    path = Path.join(System.tmp_dir!(), "fb611-#{System.unique_integer([:positive])}.log")
    File.write!(path, content)
    on_exit(fn -> File.rm_rf(path) end)
    path
  end

  describe "console_tail/2" do
    test "returns the whole file when smaller than the limit (no truncation marker)" do
      path = tmp_write("boot line 1\nboot line 2\n")
      assert Instance.console_tail(path, 64 * 1024) == "boot line 1\nboot line 2\n"
    end

    test "returns only the last n bytes with a truncation marker when the file is larger" do
      body = String.duplicate("x", 1000) <> "TAIL_MARKER_END"
      path = tmp_write(body)

      out = Instance.console_tail(path, 15)
      assert String.ends_with?(out, "TAIL_MARKER_END")
      assert out =~ "[truncated to last 15B of #{byte_size(body)}B]"
      # the marker + exactly the last 15 bytes
      assert String.ends_with?(out, "TAIL_MARKER_END")
    end

    test "nil / missing / bad path → empty string, never raises" do
      assert Instance.console_tail(nil, 1024) == ""
      assert Instance.console_tail("/no/such/fusebox/serial.log", 1024) == ""
      assert Instance.console_tail(:not_a_path, 1024) == ""
    end

    test "non-positive n → empty string" do
      path = tmp_write("data")
      assert Instance.console_tail(path, 0) == ""
      assert Instance.console_tail(path, -5) == ""
    end
  end

  describe "render_diagnostic/3" do
    test "assembles header + cgroup snapshot + console tail" do
      cgroup = %{cgroup_oom_kill: 1, cgroup_mem_peak_mb: 4096, psi_mem_some_avg10: 12.3}
      out = Instance.render_diagnostic("my-app-ingest-abc123def456", cgroup, "kernel panic!\n")

      assert out =~ "fusebox final diagnostic (B-611)"
      assert out =~ "vm: my-app-ingest-abc123def456"
      assert out =~ "cgroup+psi:"
      assert out =~ "oom_kill"
      assert out =~ "guest serial console (tail)"
      assert String.ends_with?(out, "kernel panic!\n")
    end

    test "tolerates an empty cgroup map + empty console tail" do
      out = Instance.render_diagnostic("vm-x", %{}, "")
      assert out =~ "vm: vm-x"
      assert out =~ "cgroup+psi: %{}"
    end
  end
end
