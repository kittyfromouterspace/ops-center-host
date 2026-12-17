defmodule Fusebox.VMLogsTailTest do
  @moduledoc "VM.logs/2 reads only a bounded tail of the guest-controlled serial log."
  use ExUnit.Case, async: false

  setup do
    dir = Path.join(System.tmp_dir!(), "inst-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "app-1"))
    prev = Application.get_env(:fusebox, :instance_dir)
    Application.put_env(:fusebox, :instance_dir, dir)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:fusebox, :instance_dir, prev),
        else: Application.delete_env(:fusebox, :instance_dir)

      File.rm_rf!(dir)
    end)

    %{log: Path.join([dir, "app-1", "serial.log"])}
  end

  test "returns the last N lines", %{log: log} do
    File.write!(log, Enum.map_join(1..500, "\n", &"line #{&1}") <> "\n")
    assert {:ok, tail} = Fusebox.VM.logs("app-1", 3)
    assert String.split(tail, "\n", trim: true) == ["line 498", "line 499", "line 500"]
  end

  test "a huge log is not read whole", %{log: log} do
    File.write!(log, String.duplicate("x", 4 * 1024 * 1024) <> "\nend\n")
    assert {:ok, tail} = Fusebox.VM.logs("app-1", 2)
    assert byte_size(tail) <= 1024 * 1024
    assert tail =~ "end"
  end

  test "a traversing VM name is refused" do
    assert {:error, _} = Fusebox.VM.logs("../../etc", 10)
  end
end
