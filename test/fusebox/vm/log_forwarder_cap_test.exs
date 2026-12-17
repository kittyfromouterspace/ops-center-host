defmodule Fusebox.VM.LogForwarderCapTest do
  @moduledoc """
  A guest controls what it prints to its serial console. Reading must be
  bounded per poll (memory), the file must not grow without limit (disk), and
  a truncated file must not wedge or replay the tail.
  """
  use ExUnit.Case, async: true

  alias Fusebox.VM.LogForwarder
  alias Fusebox.VM.LogForwarder.VMState

  setup do
    path = Path.join(System.tmp_dir!(), "serial-#{System.unique_integer([:positive])}.log")
    File.write!(path, "")
    on_exit(fn -> File.rm(path) end)

    %{
      path: path,
      vm: %VMState{name: "app-0123456789ab", slug: "app", log_path: path, file_size: 0}
    }
  end

  test "reads new lines and advances", %{path: path, vm: vm} do
    File.write!(path, "one\ntwo\n")
    {lines, vm} = LogForwarder.read_new_lines(vm, max_read_bytes: 1024, max_file_bytes: 10_000)
    assert lines == ["one", "two"]
    assert vm.file_size == 8

    File.write!(path, "three\n", [:append])
    {lines, _} = LogForwarder.read_new_lines(vm, max_read_bytes: 1024, max_file_bytes: 10_000)
    assert lines == ["three"]
  end

  test "one poll never reads more than max_read_bytes; the skipped part is reported", %{
    path: path,
    vm: vm
  } do
    File.write!(path, String.duplicate("x", 5000) <> "\nlast line\n")
    {lines, vm} = LogForwarder.read_new_lines(vm, max_read_bytes: 100, max_file_bytes: 1_000_000)

    assert Enum.sum(Enum.map(lines, &byte_size/1)) <= 100 + 80
    assert hd(lines) =~ "dropped"
    assert List.last(lines) == "last line"
    assert vm.file_size == File.stat!(path).size
  end

  test "the file is truncated once it exceeds max_file_bytes", %{path: path, vm: vm} do
    File.write!(path, String.duplicate("line\n", 400))
    {_lines, vm} = LogForwarder.read_new_lines(vm, max_read_bytes: 100_000, max_file_bytes: 1000)

    assert File.stat!(path).size == 0
    assert vm.file_size == 0
  end

  test "a file that shrank is read from the start, NUL padding stripped", %{path: path, vm: vm} do
    vm = %{vm | file_size: 500}
    File.write!(path, <<0, 0, 0>> <> "fresh\n")

    {lines, vm} = LogForwarder.read_new_lines(vm, max_read_bytes: 1024, max_file_bytes: 10_000)
    assert lines == ["fresh"]
    assert vm.file_size == 9
  end
end
