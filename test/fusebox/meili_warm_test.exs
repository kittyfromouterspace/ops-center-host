defmodule Fusebox.MeiliWarmTest do
  use ExUnit.Case, async: true

  alias Fusebox.MeiliWarm

  # A fake System.cmd/3: records each argv, answers from `replies` keyed on the
  # argv (first match wins), default `{"", 0}`.
  defp fake_cmd(replies \\ []) do
    test = self()

    fn exe, args, _opts ->
      argv = [exe | args]
      send(test, {:cmd, argv})

      Enum.find_value(replies, {"", 0}, fn {match, reply} ->
        if List.starts_with?(argv, match), do: reply
      end)
    end
  end

  defp status_file(%{tmp_dir: dir}, body) do
    path = Path.join(dir, "status.json")
    File.write!(path, body)
    path
  end

  describe "capture/1" do
    test "runs the helper's map verb through sudo, non-interactively" do
      assert MeiliWarm.capture(helper?: true, cmd_fun: fake_cmd()) == :ok
      assert_received {:cmd, ["sudo", "-n", "/usr/local/sbin/meili-warm", "map"]}
    end

    test "a failed map is a skip, never an error" do
      fun = fake_cmd([{["sudo"], {"Permission denied", 1}}])
      assert MeiliWarm.capture(helper?: true, cmd_fun: fun) == {:skip, {:map_failed, 1}}
    end

    test "no helper installed: no command runs" do
      assert MeiliWarm.capture(helper?: false, cmd_fun: fake_cmd()) == {:skip, :helper_absent}
      refute_received {:cmd, _}
    end

    test "a raising runner is a skip too" do
      fun = fn _, _, _ -> raise "enoent" end
      assert {:skip, {:map_failed, 127}} = MeiliWarm.capture(helper?: true, cmd_fun: fun)
    end
  end

  describe "start/1" do
    test "starts the transient unit with exactly the argv the sudoers grant allows" do
      assert MeiliWarm.start(helper?: true, cmd_fun: fake_cmd()) == :ok
      assert_received {:cmd, ["sudo", "-n" | argv]}

      # Mirrors ops_center infrastructure/roles/fusebox/templates/sudoers.j2.
      # sudo matches the WHOLE argv: change one, change both.
      assert Enum.join(argv, " ") ==
               "systemd-run --unit=meili-prewarm --collect --property=Nice=10 " <>
                 "--property=IOSchedulingClass=best-effort --property=IOSchedulingPriority=7 " <>
                 "--property=RuntimeMaxSec=1800 /usr/local/sbin/meili-warm warm"
    end

    test "a failed start (e.g. a previous unit still running) is a skip" do
      fun = fake_cmd([{["sudo"], {"Unit meili-prewarm.service already exists.", 1}}])
      assert MeiliWarm.start(helper?: true, cmd_fun: fun) == {:skip, {:start_failed, 1}}
    end
  end

  describe "status/1" do
    @describetag :tmp_dir

    test ":running while the unit is active, whatever the file says", ctx do
      path = status_file(ctx, ~s({"state":"done"}))
      fun = fake_cmd([{["systemctl", "is-active"], {"active\n", 0}}])
      assert %{state: :running} = MeiliWarm.status(helper?: true, cmd_fun: fun, status_path: path)
    end

    test ":done with the helper's numbers once the unit has exited", ctx do
      path = status_file(ctx, ~s({"state":"done","read_bytes":8890000000,"secs":41.2}))
      fun = fake_cmd([{["systemctl", "is-active"], {"inactive\n", 3}}])

      assert %{state: :done, status: %{"read_bytes" => 8_890_000_000}} =
               MeiliWarm.status(helper?: true, cmd_fun: fun, status_path: path)
    end

    test "a status left at running by a killed unit reads as :failed, not :running", ctx do
      path = status_file(ctx, ~s({"state":"running"}))
      fun = fake_cmd([{["systemctl", "is-active"], {"failed\n", 3}}])
      assert %{state: :failed} = MeiliWarm.status(helper?: true, cmd_fun: fun, status_path: path)
    end

    test ":absent when it never ran, or the helper is not installed", ctx do
      fun = fake_cmd([{["systemctl", "is-active"], {"inactive\n", 3}}])
      missing = Path.join(ctx.tmp_dir, "nope.json")

      assert %{state: :absent, status: %{}} =
               MeiliWarm.status(helper?: true, cmd_fun: fun, status_path: missing)

      assert %{state: :absent} =
               MeiliWarm.status(helper?: false, cmd_fun: fun, status_path: missing)
    end
  end
end
