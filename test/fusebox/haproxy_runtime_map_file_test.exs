defmodule Fusebox.HAProxyRuntimeMapFileTest do
  @moduledoc """
  B-13: `sync_domain_map/2` persists the desired entries to the map file, so a
  reload (every deploy on the file-model edge) loads them instead of the empty
  file Ansible seeded. The socket here is absent: the file must still be right.
  """
  use ExUnit.Case, async: false

  alias Fusebox.HAProxyRuntime, as: RT

  setup do
    dir = Path.join(System.tmp_dir!(), "fb_map_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    prev_prefixes = Application.get_env(:fusebox, :allowed_path_prefixes)
    prev_sock = Application.get_env(:fusebox, :haproxy_runtime_socket)
    Application.put_env(:fusebox, :allowed_path_prefixes, [dir <> "/"])
    Application.put_env(:fusebox, :haproxy_runtime_socket, Path.join(dir, "absent.sock"))

    on_exit(fn ->
      restore(:allowed_path_prefixes, prev_prefixes)
      restore(:haproxy_runtime_socket, prev_sock)
      File.rm_rf(dir)
    end)

    %{dir: dir}
  end

  defp restore(key, nil), do: Application.delete_env(:fusebox, key)
  defp restore(key, v), do: Application.put_env(:fusebox, key, v)

  test "the file holds the sorted desired entries, even with the socket down", %{dir: dir} do
    map = Path.join(dir, "paths.map")
    File.write!(map, "# seeded by ansible\n")

    assert {:error, _} =
             RT.sync_domain_map(map, [
               {"ops2.example.test/agents/", "be_agents"},
               {"ops.example.test/agents/", "be_agents"}
             ])

    lines = map |> File.read!() |> String.split("\n", trim: true)
    assert "ops.example.test/agents/ be_agents" in lines

    assert Enum.reject(lines, &String.starts_with?(&1, "#")) ==
             ["ops.example.test/agents/ be_agents", "ops2.example.test/agents/ be_agents"]
  end

  test "an empty desired map empties the file", %{dir: dir} do
    map = Path.join(dir, "paths.map")
    File.write!(map, "old.example.test/x/ be_old\n")
    RT.sync_domain_map(map, [])

    assert map
           |> File.read!()
           |> String.split("\n", trim: true)
           |> Enum.all?(&String.starts_with?(&1, "#"))
  end

  test "an unchanged map is not rewritten", %{dir: dir} do
    map = Path.join(dir, "paths.map")
    RT.sync_domain_map(map, [{"a.test/x/", "be_a"}])
    File.touch!(map, {{2020, 1, 1}, {0, 0, 0}})
    RT.sync_domain_map(map, [{"a.test/x/", "be_a"}])
    assert File.stat!(map).mtime == {{2020, 1, 1}, {0, 0, 0}}
  end

  test "a path outside the allowed prefixes is refused" do
    outside = Path.join(System.tmp_dir!(), "fb_outside_#{System.unique_integer([:positive])}.map")
    assert {:error, :invalid_path} = RT.sync_domain_map(outside, [{"a.test/x/", "be_a"}])
    refute File.exists?(outside)
  end
end
