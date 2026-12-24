defmodule Fusebox.ProcessesTest do
  # B-46: declared background processes, supervised in the guest by procsup.
  # The procsup tests run the real script in /bin/sh against a temp root.
  use ExUnit.Case, async: true

  alias Fusebox.Processes

  @base %{
    name: "worker",
    argv: ["php", "artisan", "queue:work"],
    run_user: nil,
    working_dir: "/opt/app",
    processes: 2,
    replicas: :all,
    start_seconds: 1,
    stop_seconds: 30,
    stop_signal: "TERM",
    gen: 0
  }

  defp spec(procs), do: %{hash: "abcdef0123456789", processes: procs}

  describe "validate/1 refuses what core must never send" do
    test "accepts a well-formed spec and normalises string replicas" do
      assert {:ok, %{processes: [p]}} = Processes.validate(spec([%{@base | replicas: "one"}]))
      assert p.replicas == :one
    end

    test "argv must be a non-empty list of non-empty strings, never a shell string" do
      for bad <- ["php artisan queue:work", [], [""], [1], nil, ["ok", "nul\0byte"]] do
        assert {:error, :bad_argv} = Processes.validate(spec([%{@base | argv: bad}])),
               inspect(bad)
      end
    end

    test "root is refused as run_user, and odd user names too" do
      assert {:error, :run_user_root_refused} =
               Processes.validate(spec([%{@base | run_user: "root"}]))

      assert {:error, {:bad_run_user, _}} = Processes.validate(spec([%{@base | run_user: "a b"}]))

      assert {:error, {:bad_run_user, _}} =
               Processes.validate(spec([%{@base | run_user: "$(id)"}]))

      assert {:ok, _} = Processes.validate(spec([%{@base | run_user: "app"}]))
    end

    test "names, bounds, signals and working_dir are checked" do
      assert {:error, {:bad_name, _}} = Processes.validate(spec([%{@base | name: "../x"}]))
      assert {:error, {:bad_name, _}} = Processes.validate(spec([%{@base | name: "Worker"}]))

      assert {:error, {:out_of_range, :processes, 17}} =
               Processes.validate(spec([%{@base | processes: 17}]))

      assert {:error, {:out_of_range, :stop_seconds, 0}} =
               Processes.validate(spec([%{@base | stop_seconds: 0}]))

      assert {:error, {:bad_stop_signal, "KILL"}} =
               Processes.validate(spec([%{@base | stop_signal: "KILL"}]))

      assert {:error, {:bad_working_dir, _}} =
               Processes.validate(spec([%{@base | working_dir: "/opt/../etc"}]))

      assert {:error, {:bad_working_dir, _}} =
               Processes.validate(spec([%{@base | working_dir: "/opt/a;b"}]))

      assert {:error, :duplicate_names} = Processes.validate(spec([@base, @base]))
      assert {:error, {:bad_hash, _}} = Processes.validate(%{hash: "x; rm", processes: []})
    end
  end

  describe "rendering keeps declared values out of the shell" do
    @tag :tmp_dir
    test "hostile argv items reach the program literally", %{tmp_dir: dir} do
      hostile = ["'; touch #{dir}/pwned; '", "$(touch #{dir}/pwned2)", "`id`", "a\nb", "\\'\""]

      {:ok, p} =
        Processes.validate_process(%{
          @base
          | argv: ["printf", "%s|"] ++ hostile,
            working_dir: dir
        })

      launcher = Path.join(dir, "l.cmd")
      File.write!(launcher, Processes.render_cmd(p))
      {out, 0} = System.cmd("sh", [launcher])
      assert out == Enum.map_join(hostile, "", &(&1 <> "|"))
      refute File.exists?(Path.join(dir, "pwned"))
      refute File.exists?(Path.join(dir, "pwned2"))
    end

    test "conf holds integers and tokens only" do
      {:ok, p} = Processes.validate_process(%{@base | run_user: "app", gen: 3})

      assert Processes.render_conf(p) ==
               "N=2\nSTART=1\nSTOP=30\nSIG=TERM\nGEN=3\nCONFIG=\nRUNUSER=app\n"
    end

    test "the app config hash lands in every conf, so an env change restarts the processes" do
      {:ok, %{processes: [p]}} =
        Processes.validate(Map.put(spec([@base]), :config_hash, "cfg123abc"))

      assert Processes.render_conf(p) =~ "CONFIG=cfg123abc\n"

      assert {:error, {:bad_config_hash, _}} =
               Processes.validate(Map.put(spec([@base]), :config_hash, "a b"))
    end

    test "stop-all and state commands target the guest supervisor" do
      assert Processes.stop_all_command() =~ "/run/ops/procsup stop-all"
      assert Processes.state_command() =~ "/run/ops/procs/*.state"
    end
  end

  describe "parse_state/1" do
    test "reads supervisor, hash and instances" do
      out =
        "supervisor=up\nhash=abc12345\n--\nname=worker\ninstance=1\npid=42\nstarted_at=10\nrestarts=3\n" <>
          "failed=1\nlast_exit=0\nlast_exit_at=9\nflapping=0\ngen=2\n--\nname=worker\ninstance=2\npid=\n" <>
          "restarts=0\nfailed=5\nflapping=1\ngen=2\n"

      assert %{supervisor: :up, hash: "abc12345", instances: [a, b]} = Processes.parse_state(out)

      assert %{
               name: "worker",
               instance: 1,
               running: true,
               restarts: 3,
               failed: 1,
               last_exit: 0,
               flapping: false
             } = a

      assert %{instance: 2, running: false, failed: 5, flapping: true} = b

      assert %{supervisor: :down, hash: nil, instances: []} =
               Processes.parse_state("supervisor=down\nhash=\n")
    end
  end

  describe "apply/4 and replicas: one" do
    defp recorder do
      test = self()

      fn vm, cmd, _opts ->
        send(test, {:exec, vm, cmd})

        cond do
          String.contains?(cmd, "supervisor=up") ->
            {:ok, %{exit_code: 0, stdout: Process.get({:state, vm}, "supervisor=up\nhash=\n")}}

          true ->
            {:ok, %{exit_code: 0, stdout: ""}}
        end
      end
    end

    test "refuses a VM of another project" do
      assert {:error, {:vm_not_of_project, _, _}} =
               Processes.apply("example_app", "other-app-v1", spec([@base]),
                 exec: recorder(),
                 siblings: fn _, _ -> [] end
               )
    end

    test "invalid specs never reach the guest" do
      assert {:error, :run_user_root_refused} =
               Processes.apply(
                 "example_app",
                 "example-app-v1",
                 spec([%{@base | run_user: "root"}]),
                 exec: fn _, _, _ -> flunk("exec called") end,
                 siblings: fn _, _ -> [] end
               )
    end

    test "a `one` process is removed from siblings and its stop awaited before the target starts it" do
      one = %{@base | replicas: :one, processes: 1}

      assert :ok =
               Processes.apply("example_app", "example-app-v2", spec([one]),
                 exec: recorder(),
                 siblings: fn "example_app", "example-app-v2" -> ["example-app-v1"] end,
                 sleep: fn _ -> :ok end
               )

      assert_received {:exec, "example-app-v1", rm}
      assert rm =~ "rm -f /run/ops/procs.d/worker.conf"
      assert_received {:exec, "example-app-v1", state}
      assert state =~ "supervisor=up"
      assert_received {:exec, "example-app-v2", install}
      assert install =~ "procs.d/worker.cmd"
    end

    test "a sibling still running the `one` process blocks the start" do
      one = %{@base | replicas: :one, processes: 1}

      Process.put(
        {:state, "example-app-v1"},
        "supervisor=up\nhash=\n--\nname=worker\ninstance=1\npid=7\n"
      )

      assert {:error, {:sibling_still_running, "example-app-v1", ["worker"]}} =
               Processes.apply("example_app", "example-app-v2", spec([one]),
                 exec: recorder(),
                 siblings: fn _, _ -> ["example-app-v1"] end,
                 sleep: fn _ -> :ok end,
                 wait_budget_ms: 0
               )

      refute_received {:exec, "example-app-v2", _}
    end

    test "an unreachable sibling blocks the start (it may still run the process)" do
      one = %{@base | replicas: :one, processes: 1}
      exec = fn _vm, _cmd, _ -> {:error, :ehostunreach} end

      assert {:error, {:sibling_unreachable, "example-app-v1", _}} =
               Processes.apply("example_app", "example-app-v2", spec([one]),
                 exec: exec,
                 siblings: fn _, _ -> ["example-app-v1"] end
               )
    end

    test "`all` processes do not touch siblings" do
      assert :ok =
               Processes.apply("example_app", "example-app-v2", spec([@base]),
                 exec: recorder(),
                 siblings: fn _, _ -> flunk("siblings consulted") end
               )
    end
  end

  describe "stop_all/2 (before every VM stop)" do
    test "reads the largest stop_seconds, then stops with a bound above it" do
      test = self()

      exec = fn vm, cmd, opts ->
        send(test, {:exec, vm, cmd, opts[:timeout]})

        if cmd =~ "STOP=",
          do: {:ok, %{exit_code: 0, stdout: "45\n"}},
          else: {:ok, %{exit_code: 0, stdout: ""}}
      end

      assert :ok = Processes.stop_all("example-app-v1", exec: exec)
      assert_received {:exec, "example-app-v1", read, _}
      assert read =~ "procs.d/*.conf"
      assert_received {:exec, "example-app-v1", stop, timeout}
      assert stop =~ "procsup stop-all"
      assert stop =~ "timeout 55"
      assert timeout >= 60_000
    end

    test "no processes in the VM: nothing to stop, quickly" do
      exec = fn _vm, cmd, _ ->
        if cmd =~ "STOP=",
          do: {:ok, %{exit_code: 0, stdout: ""}},
          else: flunk("stop-all without processes")
      end

      assert :ok = Processes.stop_all("example-app-v1", exec: exec)
    end

    test "fail-open: an unreachable guest never blocks the stop" do
      assert {:error, _} =
               Processes.stop_all("example-app-v1", exec: fn _, _, _ -> {:error, :timeout} end)
    end
  end

  # --- procsup in a real /bin/sh -------------------------------------------------

  describe "procsup" do
    # ExUnit's tmp_dir names carry spaces and quotes; working_dir validation
    # (rightly) refuses those, so these tests use a plain path of their own.
    setup do
      root = Path.join(System.tmp_dir!(), "procsup-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)

      on_exit(fn ->
        System.cmd("sh", [
          "-c",
          "[ -x #{root}/procsup ] && PROCSUP_ROOT=#{root} timeout 30 #{root}/procsup stop-all; true"
        ])

        File.rm_rf!(root)
      end)

      %{tmp_dir: root}
    end

    defp install(root, procs, env \\ []) do
      {:ok, %{processes: ps}} = Processes.validate(spec(procs))
      cmd = Processes.install_command(ps, "abcdef0123456789", root)

      {_, 0} =
        System.cmd("sh", ["-c", cmd],
          env: [{"PROCSUP_TICK", "1"} | env],
          stderr_to_stdout: true
        )

      :ok
    end

    defp state(root),
      do:
        Processes.parse_state(
          elem(
            System.cmd("sh", ["-c", String.replace(Processes.state_command(), "/run/ops", root)]),
            0
          )
        )

    defp eventually(fun, tries \\ 60) do
      case fun.() do
        true ->
          :ok

        _ when tries > 0 ->
          Process.sleep(250)
          eventually(fun, tries - 1)

        other ->
          flunk("condition not met: #{inspect(other)}")
      end
    end

    defp stop_all(root) do
      {_, 0} =
        System.cmd("sh", ["-c", "timeout 60 #{root}/procsup stop-all"],
          env: [{"PROCSUP_ROOT", root}]
        )
    end

    defp proc(dir, name, script, extra \\ %{}) do
      Map.merge(
        %{@base | name: name, argv: ["sh", "-c", script], working_dir: dir, processes: 1},
        extra
      )
    end

    test "a clean exit after start_seconds is a restart, not a failure", %{tmp_dir: root} do
      install(root, [proc(root, "maxtime", "sleep 1.2; exit 0", %{start_seconds: 1})])
      eventually(fn -> match?(%{instances: [%{restarts: r}]} when r >= 2, state(root)) end)
      assert %{supervisor: :up, hash: "abcdef0123456789", instances: [i]} = state(root)
      assert i.failed == 0
      refute i.flapping
      assert i.last_exit == 0
      stop_all(root)
    end

    test "an early or non-zero exit fails, and repeated failures flap", %{tmp_dir: root} do
      install(root, [proc(root, "crash", "exit 3")], [
        {"PROCSUP_BACKOFF_BASE", "0"},
        {"PROCSUP_FLAP_COUNT", "3"}
      ])

      eventually(fn -> match?(%{instances: [%{flapping: true}]}, state(root)) end)
      assert %{instances: [i]} = state(root)
      assert i.failed >= 3
      assert i.last_exit == 3
      stop_all(root)
    end

    test "stop sends the stop signal and waits for the process to finish", %{tmp_dir: root} do
      mark = Path.join(root, "graceful")
      script = "trap 'echo done > #{mark}; exit 0' TERM; while :; do sleep 0.2; done"
      install(root, [proc(root, "graceful", script, %{stop_seconds: 10})])
      eventually(fn -> match?(%{instances: [%{running: true}]}, state(root)) end)
      Process.sleep(500)
      stop_all(root)
      assert File.read!(mark) == "done\n"
      assert %{supervisor: :down, instances: []} = state(root)
    end

    test "a process ignoring the signal is killed after stop_seconds", %{tmp_dir: root} do
      # A marker unique to this run: other runs of this test on the same
      # machine must not be counted.
      marker = "stubborn-#{System.unique_integer([:positive])}"
      script = "trap '' TERM; while :; do sleep 0.2; done # #{marker}"
      install(root, [proc(root, "stubborn", script, %{stop_seconds: 1})])
      eventually(fn -> match?(%{instances: [%{running: true}]}, state(root)) end)
      Process.sleep(300)
      started = System.monotonic_time(:millisecond)
      stop_all(root)
      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < 15_000
      # pgrep never matches itself; exit 1 = nothing left
      assert {_, 1} = System.cmd("pgrep", ["-f", marker])
    end

    test "process output is discarded, nothing is written beside procsup's own files", %{
      tmp_dir: root
    } do
      install(root, [proc(root, "chatty", "echo secret-record; echo secret-err >&2; sleep 5")])
      eventually(fn -> match?(%{instances: [%{running: true}]}, state(root)) end)
      {grep, _} = System.cmd("grep", ["-rl", "secret-", root])
      # Only the launcher (which contains the script text) may mention it.
      assert grep |> String.split("\n", trim: true) |> Enum.all?(&String.ends_with?(&1, ".cmd"))
      stop_all(root)
    end

    test "a changed declaration restarts its instances; a removed one stops", %{tmp_dir: root} do
      install(root, [proc(root, "a", "sleep 30"), proc(root, "b", "sleep 30")])
      eventually(fn -> match?(%{instances: [_, _]}, state(root)) end)
      %{instances: insts} = state(root)
      a1 = Enum.find(insts, &(&1.name == "a"))

      install(root, [proc(root, "a", "sleep 30", %{gen: 1})])

      eventually(fn ->
        case state(root) do
          %{instances: [%{name: "a", gen: 1, running: true}]} -> true
          other -> other
        end
      end)

      %{instances: [a2]} = state(root)
      assert a2.started_at >= a1.started_at
      stop_all(root)
    end
  end
end
