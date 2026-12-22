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
    {entries, _} = LogForwarder.poll_vm(vm, [forward: true] ++ @opts)
    msgs = Enum.map(entries, & &1["_msg"])
    assert msgs == ["[warning] boom", "DB_PASSWORD=[REDACTED]"]
    assert hd(entries)["level"] == "warning"
    assert hd(entries)["source"] == "serial"
  end

  test "the forwarding switch defaults to off" do
    refute LogForwarder.forward?()
  end
end
