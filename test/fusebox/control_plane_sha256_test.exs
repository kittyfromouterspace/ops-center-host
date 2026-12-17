defmodule Fusebox.ControlPlaneSha256Test do
  use ExUnit.Case, async: true

  alias Fusebox.ControlPlane

  describe "sha256_file/1" do
    test "returns the streaming sha256 hex of the file content" do
      tmp = Path.join(System.tmp_dir!(), "fusebox-sha-#{:rand.uniform(1_000_000)}.bin")
      File.write!(tmp, "hello world")

      try do
        expected =
          :crypto.hash(:sha256, "hello world") |> Base.encode16(case: :lower)

        assert {:ok, ^expected} = ControlPlane.sha256_file(tmp)
      after
        File.rm(tmp)
      end
    end

    test "handles a file larger than the streaming chunk size" do
      tmp = Path.join(System.tmp_dir!(), "fusebox-sha-big-#{:rand.uniform(1_000_000)}.bin")

      # 2 MiB of deterministic data — exceeds the 1 MiB streaming chunk so
      # we exercise the multi-chunk path.
      content = :binary.copy(<<"x">>, 2 * 1024 * 1024)
      File.write!(tmp, content)

      try do
        expected = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
        assert {:ok, ^expected} = ControlPlane.sha256_file(tmp)
      after
        File.rm(tmp)
      end
    end

    test "returns an error tuple for missing files" do
      assert {:error, :enoent} = ControlPlane.sha256_file("/tmp/does-not-exist-fusebox-test")
    end
  end

  describe "verify_tarball_hash/2 — B-235 artifact integrity gate" do
    setup do
      content = "release tarball bytes #{:rand.uniform(1_000_000)}"
      hash = :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
      tmp = Path.join(System.tmp_dir!(), "fusebox-tar-#{:rand.uniform(1_000_000)}.tar.gz")
      File.write!(tmp, content)
      on_exit(fn -> File.rm(tmp) end)
      %{tmp: tmp, hash: hash}
    end

    test "ok when the tarball content matches the content-address hash", %{tmp: tmp, hash: hash} do
      assert :ok = ControlPlane.verify_tarball_hash(tmp, hash)
    end

    test "explicit mismatch error on a corrupt/partial tarball (not an opaque tar_error)", %{
      tmp: tmp
    } do
      bad = String.duplicate("0", 64)

      assert {:error, {:artifact_hash_mismatch, expected: ^bad, actual: actual}} =
               ControlPlane.verify_tarball_hash(tmp, bad)

      assert is_binary(actual)
    end

    test "skips the check for the empty-hash backward-compat shim", %{tmp: tmp} do
      assert :ok = ControlPlane.verify_tarball_hash(tmp, "")
    end

    test "unreadable tarball surfaces a distinct error" do
      assert {:error, {:artifact_hash_unreadable, _}} =
               ControlPlane.verify_tarball_hash(
                 "/tmp/nope-fusebox-#{:rand.uniform(9_999)}",
                 "abc"
               )
    end
  end
end
