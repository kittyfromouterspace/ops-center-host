defmodule Fusebox.ControlPlaneRegisterArtifactTest do
  # async: false — we share the global Fusebox.LockManager and we
  # mutate :fusebox, :allowed_path_prefixes for the FS guard.
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  setup_all do
    case Process.whereis(Fusebox.LockManager) do
      nil -> {:ok, _} = Fusebox.LockManager.start_link([])
      _pid -> :ok
    end

    :ok
  end

  setup do
    base =
      System.tmp_dir!()
      |> Path.join("fb-cp-reg-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base)

    # FS.ensure_dir validates against allowed_path_prefixes; tests run
    # under /tmp, so override the allow-list for the duration of this
    # test process.
    prev_prefixes = Application.get_env(:fusebox, :allowed_path_prefixes)

    Application.put_env(
      :fusebox,
      :allowed_path_prefixes,
      [base <> "/", "/tmp/"]
    )

    on_exit(fn ->
      File.rm_rf!(base)

      case prev_prefixes do
        nil -> Application.delete_env(:fusebox, :allowed_path_prefixes)
        val -> Application.put_env(:fusebox, :allowed_path_prefixes, val)
      end
    end)

    %{base: base}
  end

  defp tmp_source(content) do
    path =
      Path.join(
        System.tmp_dir!(),
        "src-#{System.unique_integer([:positive])}.bin"
      )

    File.write!(path, content)
    path
  end

  describe "register_artifact/3" do
    test "returns :source_not_found when source is missing" do
      assert {:error, :source_not_found} =
               ControlPlane.register_artifact("wiki", "/nonexistent/source.ext4",
                 artifact_dir: System.tmp_dir!()
               )
    end

    test "returns :source_not_found when source is a directory", %{base: base} do
      dir = Path.join(base, "not-a-file")
      File.mkdir_p!(dir)

      assert {:error, :source_not_found} =
               ControlPlane.register_artifact("wiki", dir, artifact_dir: base)
    end

    test "registers a basic file: hashes, copies, returns metadata", %{base: base} do
      content = "hello-fusebox-artifact"
      src = tmp_source(content)
      expected_hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
      expected_size = byte_size(content)

      assert {:ok,
              %{artifact_hash: ^expected_hash, artifact_path: target, size_bytes: ^expected_size}} =
               ControlPlane.register_artifact("wiki", src, artifact_dir: base)

      assert target == Path.join([base, "wiki", "#{expected_hash}.ext4"])
      assert File.exists?(target)
      assert File.read!(target) == content

      File.rm!(src)
    end

    test "is idempotent when the same content is re-registered", %{base: base} do
      content = "idempotent-payload"
      src = tmp_source(content)
      expected_hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

      assert {:ok, %{artifact_path: target1}} =
               ControlPlane.register_artifact("wiki", src, artifact_dir: base)

      # Tag mtime so we can confirm the second call is a no-op.
      mtime_before = File.stat!(target1).mtime

      # Sleep one second — most filesystems have 1s mtime resolution.
      Process.sleep(1_100)

      assert {:ok, %{artifact_hash: ^expected_hash, artifact_path: target2}} =
               ControlPlane.register_artifact("wiki", src, artifact_dir: base)

      assert target1 == target2
      assert File.stat!(target2).mtime == mtime_before

      File.rm!(src)
    end

    test "post-copy verification: hash mismatch is detected", %{base: base} do
      content = "good-content"
      src = tmp_source(content)
      expected_hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

      # Pre-place a file at the canonical target with different content but
      # the same name (collision). The function must detect via re-hash and
      # return :hash_collision_at_target_path.
      target = Path.join([base, "wiki", "#{expected_hash}.ext4"])
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, "tampered-different-bytes-of-different-length")

      assert {:error, :hash_collision_at_target_path} =
               ControlPlane.register_artifact("wiki", src, artifact_dir: base)

      File.rm!(src)
    end

    test "handles a multi-chunk file correctly", %{base: base} do
      # Force more than one 1 MB read from the streaming hasher.
      bytes = :crypto.strong_rand_bytes(2 * 1024 * 1024 + 137)
      src = tmp_source(bytes)
      expected_hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      expected_size = byte_size(bytes)

      assert {:ok, %{artifact_hash: ^expected_hash, size_bytes: ^expected_size}} =
               ControlPlane.register_artifact("ops_center", src, artifact_dir: base)

      File.rm!(src)
    end

    test "artifact_path_for/3 matches the path used by register_artifact", %{base: base} do
      content = "predictable"
      src = tmp_source(content)
      hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)

      predicted = ControlPlane.artifact_path_for("wiki", hash, artifact_dir: base)

      assert {:ok, %{artifact_path: ^predicted}} =
               ControlPlane.register_artifact("wiki", src, artifact_dir: base)

      File.rm!(src)
    end
  end
end
