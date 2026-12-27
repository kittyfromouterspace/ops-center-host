defmodule Fusebox.VM.LogForwarderShipTest do
  @moduledoc """
  B-5179: the guest console stays on the host unless the operator turns
  forwarding on; forwarded lines are stripped and redacted.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.LogForwarder
  alias Fusebox.VM.LogForwarder.VMState

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "b5179-serial-#{Base.url_encode64(:crypto.strong_rand_bytes(9))}.log"
      )

    File.write!(path, "")
    on_exit(fn -> File.rm(path) end)

    %{
      path: path,
      vm: %VMState{name: "app-0123456789ab", slug: "app", log_path: path, file_size: 0}
    }
  end

  @opts [max_read_bytes: 1024, max_file_bytes: 10_000]

  test "by default nothing leaves the host", %{path: path, vm: vm} do
    File.write!(path, "hello\n")
    {entries, vm} = LogForwarder.poll_vm(vm, @opts)
    assert entries == []
    assert vm.file_size == 6
  end

  test "the size cap still holds when not forwarding", %{path: path, vm: vm} do
    File.write!(path, String.duplicate("x\n", 100))
    {[], vm} = LogForwarder.poll_vm(vm, max_read_bytes: 1024, max_file_bytes: 50)
    assert vm.file_size == 0
    assert File.stat!(path).size == 0
  end

  test "forwarded lines carry no ANSI codes and no secrets", %{path: path, vm: vm} do
    File.write!(path, "\e[33m[warning] boom\e[0m\nDB_PASSWORD=hunter2hunter2\n")
    {entries, _} = LogForwarder.poll_vm(vm, [forward: :all] ++ @opts)
    msgs = Enum.map(entries, & &1["_msg"])
    assert msgs == ["[warning] boom", "DB_PASSWORD=[REDACTED]"]
    assert hd(entries)["level"] == "warning"
    assert hd(entries)["source"] == "serial"
  end

  test "the forwarding switch defaults to off" do
    refute LogForwarder.forward?()
  end

  describe "per-VM console mode (marker in the instance dir)" do
    setup %{path: path} do
      dir =
        Path.join(
          Path.dirname(path),
          "b5179-vm-#{Base.url_encode64(:crypto.strong_rand_bytes(9))}"
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "set_console_forwarding/2 records all, system or off", %{dir: dir} do
      assert LogForwarder.console_forwarding(dir) == :off
      :ok = LogForwarder.set_console_forwarding(dir, :all)
      assert LogForwarder.console_forwarding(dir) == :all
      :ok = LogForwarder.set_console_forwarding(dir, "system")
      assert LogForwarder.console_forwarding(dir) == :system
      :ok = LogForwarder.set_console_forwarding(dir, true)
      assert LogForwarder.console_forwarding(dir) == :all
      :ok = LogForwarder.set_console_forwarding(dir, :off)
      assert LogForwarder.console_forwarding(dir) == :off
      :ok = LogForwarder.set_console_forwarding(dir, nil)
      assert LogForwarder.console_forwarding(dir) == :off
      :ok = LogForwarder.set_console_forwarding(dir, "junk")
      assert LogForwarder.console_forwarding(dir) == :off
    end

    test "an empty marker (written by an earlier build) means all", %{dir: dir} do
      File.write!(Path.join(dir, "console_forwarding"), "")
      assert LogForwarder.console_forwarding(dir) == :all
    end

    test "system mode drops the app's own log lines and keeps the rest", %{dir: dir} do
      log = Path.join(dir, "serial.log")

      File.write!(log, """
      00:46:13.747 module=Foo.Bar [warning] \e[33mslow query\e[0m
      00:46:13.748 [info] GET /api/x
      [    1.234567] EXT4-fs (vda): mounted filesystem
      [   12.000001] Out of memory: Killed process 412 (beam.smp)
      Kernel pid terminated (application_controller)
      + exec /opt/app/bin/app start
      """)

      vm = %VMState{name: "app-0123456789ab", slug: "app", log_path: log, file_size: 0}
      :ok = LogForwarder.set_console_forwarding(dir, :system)

      {entries, _} =
        LogForwarder.poll_vm(vm, [forward: LogForwarder.forward_mode(vm)] ++ @opts)

      assert Enum.map(entries, & &1["_msg"]) == [
               "[    1.234567] EXT4-fs (vda): mounted filesystem",
               "[   12.000001] Out of memory: Killed process 412 (beam.smp)",
               "Kernel pid terminated (application_controller)",
               "+ exec /opt/app/bin/app start"
             ]
    end

    test "all mode forwards every line; off forwards none", %{dir: dir} do
      log = Path.join(dir, "serial.log")
      File.write!(log, "00:46:13.748 [info] GET /api/x\n\e[1mhello\e[0m\n")
      vm = %VMState{name: "app-0123456789ab", slug: "app", log_path: log, file_size: 0}

      {[], _} = LogForwarder.poll_vm(vm, [forward: LogForwarder.forward_mode(vm)] ++ @opts)

      :ok = LogForwarder.set_console_forwarding(dir, :all)
      {entries, _} = LogForwarder.poll_vm(vm, [forward: LogForwarder.forward_mode(vm)] ++ @opts)
      assert Enum.map(entries, & &1["_msg"]) == ["00:46:13.748 [info] GET /api/x", "hello"]
    end
  end

  describe "app_log_line?/1" do
    test "recognises logger output with a time and a level tag" do
      for line <- [
            "00:46:13.747 [info] GET /",
            "00:46:13.747 module=Foo request_id=abc [warning] boom",
            "2026-12-23 00:46:13.747 [error] x",
            "2026-12-23T00:46:13.747Z [debug] y",
            "\e[22m00:46:13.747 [notice] z"
          ] do
        assert LogForwarder.app_log_line?(line), line
      end
    end

    test "kernel, init and crash output are not app log lines" do
      for line <- [
            "[    1.234567] random: crng init done",
            "Kernel pid terminated (application_controller) ({application_start_failure})",
            "Crash dump is being written to: erl_crash.dump...done",
            "+ exec /opt/app/bin/app start",
            "[info] no time prefix"
          ] do
        refute LogForwarder.app_log_line?(line), line
      end
    end
  end

  test "the service tag is the project slug, without the artifact hash" do
    assert LogForwarder.vm_name_to_slug("ops-center-77a6da46e752") == "ops_center"
    assert LogForwarder.vm_name_to_slug("webapp-5244152eaae8") == "webapp"
    assert LogForwarder.vm_name_to_slug("my-app-v1712800000") == "my_app"
  end
end
