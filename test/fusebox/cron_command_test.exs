defmodule Fusebox.CronCommandTest do
  @moduledoc """
  B-44: the host half of command crons. The host runs only well-formed
  declared commands, enforces its own caps, never interpolates arguments,
  runs only in the named project's VM, and reports whether a failure
  happened before or after the command started.
  """
  use ExUnit.Case, async: false

  alias Fusebox.CronCommand

  @spec_ok %{argv: ["php", "artisan", "schedule:run"], timeout_s: 120}

  defp vms do
    [
      %{name: "example-app-0123456789ab", ip: "172.20.1.10", state: :running},
      %{name: "other-app-0123456789ab", ip: "172.20.1.11", state: :running}
    ]
  end

  defp opts(exec) do
    [list_vms: fn -> {:ok, vms()} end, exec: exec, token: "t0ken"]
  end

  describe "validate/1 (the host does not trust the control plane)" do
    test "accepts a declared argv and a bounded timeout" do
      assert {:ok, %{argv: ["php", "artisan", "schedule:run"], timeout_s: 120}} =
               CronCommand.validate(@spec_ok)
    end

    test "accepts string keys (the spec crosses the cluster as a plain map)" do
      assert {:ok, _} = CronCommand.validate(%{"argv" => ["true"], "timeout_s" => 5})
    end

    test "refuses a shell string instead of an argv list" do
      assert {:error, {:invalid_spec, _}} =
               CronCommand.validate(%{argv: "php artisan schedule:run", timeout_s: 60})
    end

    test "refuses empty argv, empty items, too many items and too long items" do
      for argv <- [[], [""], List.duplicate("x", 33), [String.duplicate("a", 1025)]] do
        assert {:error, {:invalid_spec, _}} = CronCommand.validate(%{argv: argv, timeout_s: 60}),
               "accepted #{inspect(argv, limit: 3)}"
      end
    end

    test "refuses control characters, NUL and single quotes" do
      for bad <- ["a\nb", "a\0b", "a\tb", "it's"] do
        assert {:error, {:invalid_spec, _}} =
                 CronCommand.validate(%{argv: ["echo", bad], timeout_s: 60}),
               "accepted #{inspect(bad)}"
      end
    end

    test "enforces its own timeout cap" do
      assert {:error, {:invalid_spec, _}} =
               CronCommand.validate(%{argv: ["true"], timeout_s: 3601})

      assert {:error, {:invalid_spec, _}} = CronCommand.validate(%{argv: ["true"], timeout_s: 0})
      assert {:error, {:invalid_spec, _}} = CronCommand.validate(%{argv: ["true"]})
    end
  end

  describe "command_line/3" do
    test "single-quotes every argument, so nothing is interpolated" do
      line = CronCommand.command_line(["echo", "$HOME", "`id`", "a;b", "x\"y"], 60, "tok")

      assert line =~ ~s('echo' '$HOME' '`id`' 'a;b' 'x"y')
      refute line =~ ~s( $HOME )
    end

    test "runs in /opt/app as the app's run user, under a KILL timeout, output discarded" do
      line = CronCommand.command_line(["php", "artisan", "schedule:run"], 120, "tok")

      assert line =~ "cd /opt/app"
      assert line =~ "APP_RUN_USER"
      assert line =~ "run_as setsid sh -c"
      assert line =~ "timeout -s KILL 120"
      assert line =~ ">/dev/null 2>&1"
      assert line =~ "/run/opscenter-cron/tok.pid"
    end

    test "does not chown the app tree on every run (unlike the launch shim)" do
      refute CronCommand.command_line(["true"], 5, "tok") =~ "chown -R"
    end
  end

  describe "run/4" do
    test "runs in the project's VM at that address and reports the exit code" do
      parent = self()

      exec = fn vm, cmd, o ->
        send(parent, {:exec, vm, cmd, o})
        {:ok, %{stdout: "personal data", stderr: "", exit_code: 0}}
      end

      assert {:ok, %{exit_code: 0, timed_out: false, interrupted: false} = res} =
               CronCommand.run("example_app", "172.20.1.10", @spec_ok, opts(exec))

      refute Map.has_key?(res, :stdout)
      refute Map.has_key?(res, :output)
      assert_received {:exec, "example-app-0123456789ab", cmd, o}
      assert cmd =~ "'schedule:run'"
      assert o[:timeout] == (120 + 15) * 1000
    end

    test "a non-zero exit is reported, 137 as a timeout" do
      exec3 = fn _, _, _ -> {:ok, %{stdout: "", stderr: "", exit_code: 3}} end
      exec137 = fn _, _, _ -> {:ok, %{stdout: "", stderr: "", exit_code: 137}} end

      assert {:ok, %{exit_code: 3, timed_out: false}} =
               CronCommand.run("example_app", "172.20.1.10", @spec_ok, opts(exec3))

      assert {:ok, %{exit_code: 137, timed_out: true}} =
               CronCommand.run("example_app", "172.20.1.10", @spec_ok, opts(exec137))
    end

    test "refuses another project's VM, or an address with no VM: not started" do
      exec = fn _, _, _ -> flunk("must not exec") end

      assert {:error, {:not_started, :vm_not_found}} =
               CronCommand.run("example_app", "172.20.1.11", @spec_ok, opts(exec))

      assert {:error, {:not_started, :vm_not_found}} =
               CronCommand.run("example_app", "172.20.1.99", @spec_ok, opts(exec))
    end

    test "an invalid spec never reaches the VM" do
      exec = fn _, _, _ -> flunk("must not exec") end

      assert {:error, {:not_started, {:invalid_spec, _}}} =
               CronCommand.run(
                 "example_app",
                 "172.20.1.10",
                 %{argv: "rm -rf /", timeout_s: 5},
                 opts(exec)
               )
    end

    test "SSH failures before the exec request are not started, after it the result is lost" do
      for {err, class} <- [
            {{:ssh_connect_failed, :econnrefused}, :not_started},
            {{:channel_failed, :closed}, :not_started},
            {{:ssh_failed, :could_not_log_in}, :not_started},
            {:timeout, :lost},
            {:closed, :lost}
          ] do
        exec = fn _, _, _ -> {:error, err} end

        assert {:error, {^class, ^err}} =
                 CronCommand.run("example_app", "172.20.1.10", @spec_ok, opts(exec)),
               "#{inspect(err)} should be #{class}"
      end
    end
  end

  describe "drain/2 (a VM is being stopped while a command runs)" do
    test "with nothing running it returns at once and sends nothing" do
      exec = fn _, _, _ -> flunk("must not exec") end
      assert :ok = CronCommand.drain("example-app-0123456789ab", exec: exec, grace_ms: 50)
    end

    test "TERMs the running command's process group and the run reports interrupted" do
      parent = self()
      vm = "example-app-0123456789ab"

      run_exec = fn _, _, _ ->
        send(parent, :started)

        receive do
          :finish -> {:ok, %{stdout: "", stderr: "", exit_code: 143}}
        end
      end

      runner =
        Task.async(fn ->
          CronCommand.run("example_app", "172.20.1.10", @spec_ok, opts(run_exec))
        end)

      assert_receive :started, 1_000

      term_exec = fn ^vm, cmd, _ ->
        send(parent, {:term, cmd})
        send(runner.pid, :finish)
        {:ok, %{stdout: "", stderr: "", exit_code: 0}}
      end

      assert :ok = CronCommand.drain(vm, exec: term_exec, grace_ms: 2_000)
      assert_received {:term, cmd}
      assert cmd =~ "kill -TERM -"
      assert cmd =~ "/run/opscenter-cron/"

      assert {:ok, %{interrupted: true, exit_code: 143}} = Task.await(runner)
    end

    test "gives up after the grace period when the command does not end" do
      parent = self()

      run_exec = fn _, _, _ ->
        send(parent, :started)

        receive do
          :never -> :ok
        end
      end

      runner =
        Task.async(fn ->
          CronCommand.run("example_app", "172.20.1.10", @spec_ok, opts(run_exec))
        end)

      assert_receive :started, 1_000
      term_exec = fn _, _, _ -> {:ok, %{stdout: "", stderr: "", exit_code: 0}} end

      {us, :ok} =
        :timer.tc(fn ->
          CronCommand.drain("example-app-0123456789ab", exec: term_exec, grace_ms: 300)
        end)

      assert us >= 300_000
      assert us < 2_000_000
      Task.shutdown(runner, :brutal_kill)
    end
  end
end

defmodule Fusebox.CronCommandWiringTest do
  @moduledoc "B-44: the RPC entry point and the stop hooks."
  use ExUnit.Case, async: false

  alias Fusebox.CronCommand

  setup do
    prev = Application.get_env(:fusebox, :cron_drain_grace_ms)
    Application.put_env(:fusebox, :cron_drain_grace_ms, 200)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:fusebox, :cron_drain_grace_ms, prev),
        else: Application.delete_env(:fusebox, :cron_drain_grace_ms)
    end)
  end

  test "Fusebox.ControlPlane.run_cron_command/3 validates before anything runs" do
    assert {:error, {:not_started, {:invalid_spec, _}}} =
             Fusebox.ControlPlane.run_cron_command("example_app", "172.20.1.10", %{
               argv: "id",
               timeout_s: 5
             })
  end

  test "Fusebox.ControlPlane.run_cron_command/3 refuses an address with no VM of that project" do
    assert {:error, {:not_started, :vm_not_found}} =
             Fusebox.ControlPlane.run_cron_command("example_app", "203.0.113.7", %{
               argv: ["true"],
               timeout_s: 5
             })
  end

  for {label, stop} <- [
        {"stop_app/2", quote(do: fn vm -> Fusebox.VM.stop_app(vm, timeout: 1_000) end)},
        {"stop/2", quote(do: fn vm -> Fusebox.VM.stop(vm) end)}
      ] do
    test "Fusebox.VM.#{label} drains running cron commands first" do
      vm = "example-app-drain#{System.unique_integer([:positive])}"
      parent = self()

      holder =
        spawn(fn ->
          {:ok, _} = Registry.register(Fusebox.CronCommandRegistry, vm, "tok")
          send(parent, :registered)

          receive do
            {:cron_interrupted, "tok"} -> send(parent, :interrupted)
          end
        end)

      assert_receive :registered
      _ = unquote(stop).(vm)
      assert_receive :interrupted, 1_000
      Process.exit(holder, :kill)
    end
  end

  test "drain is a no-op for a VM with no running command" do
    assert :ok = CronCommand.drain("example-app-idle")
  end
end
