defmodule Fusebox.EnvWriteSecureTest do
  @moduledoc """
  Env files carry a project's secrets. They are created 0600 from the first
  byte (no write-then-chmod window), and a path is refused when a component
  below the allowed prefix is a symlink or the path climbs out with "..".
  """
  use ExUnit.Case, async: false

  setup do
    root = Path.join(System.tmp_dir!(), "envw-#{System.unique_integer([:positive])}")
    env_dir = Path.join(root, "env")
    File.mkdir_p!(env_dir)

    prev_dir = Application.get_env(:fusebox, :env_dir)
    prev_prefixes = Application.get_env(:fusebox, :allowed_path_prefixes)
    Application.put_env(:fusebox, :env_dir, env_dir)
    Application.put_env(:fusebox, :allowed_path_prefixes, [env_dir <> "/"])

    on_exit(fn ->
      restore(:env_dir, prev_dir)
      restore(:allowed_path_prefixes, prev_prefixes)
      File.rm_rf!(root)
    end)

    %{root: root, env_dir: env_dir}
  end

  defp restore(key, nil), do: Application.delete_env(:fusebox, key)
  defp restore(key, val), do: Application.put_env(:fusebox, key, val)

  test "writes the env file 0600", %{env_dir: env_dir} do
    assert {:ok, %{path: path}} = Fusebox.Env.write("app", "SECRET=1\n")
    assert path == Path.join(env_dir, "app.env")
    assert {:ok, %{mode: mode}} = File.stat(path)
    assert Bitwise.band(mode, 0o777) == 0o600
  end

  test "refuses a symlinked env file and never writes through it", %{root: root, env_dir: env_dir} do
    victim = Path.join(root, "victim")
    File.write!(victim, "untouched")
    File.ln_s!(victim, Path.join(env_dir, "app.env"))

    assert {:error, :invalid_path} = Fusebox.Env.write("app", "SECRET=1\n")
    assert File.read!(victim) == "untouched"
  end

  test "FS.validate_path refuses a symlinked directory below the prefix", %{
    root: root,
    env_dir: env_dir
  } do
    File.mkdir_p!(Path.join(root, "outside"))
    File.ln_s!(Path.join(root, "outside"), Path.join(env_dir, "sub"))

    assert {:error, :invalid_path} = Fusebox.FS.validate_path(Path.join(env_dir, "sub/x.env"))
  end

  test "FS.validate_path refuses .. escapes", %{env_dir: env_dir} do
    assert {:error, :invalid_path} = Fusebox.FS.validate_path(env_dir <> "/../escape.env")
  end

  test "FS.validate_path accepts a plain path below the prefix", %{env_dir: env_dir} do
    assert :ok = Fusebox.FS.validate_path(Path.join(env_dir, "a/b.env"))
  end
end
