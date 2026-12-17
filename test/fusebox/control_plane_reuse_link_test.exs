defmodule Fusebox.ControlPlaneReuseLinkTest do
  # async: false — mutates :fusebox, :allowed_path_prefixes for the FS guard
  # (mirrors control_plane_register_artifact_test.exs).
  use ExUnit.Case, async: false

  alias Fusebox.ControlPlane

  # B-200: a reuse-dependent (e.g. my_app_ingest rides my_app's artifact via
  # `artifact_source_slug`) has no tarball of its own — the file lives under the
  # SOURCE slug. `maybe_link_reused_artifact/3` links it under the dependent slug on
  # the fly so the normal path resolution + on-disk pre-flight find it, instead of an
  # operator hand-creating the symlink on every source deploy (the 2026-06-14 USPTO
  # ingest strand). These tests pin the link/idempotency/no-op contract.

  @hash "deadbeefcafe0000111122223333444455556666777788889999aaaabbbbcccc"

  setup do
    base =
      System.tmp_dir!()
      |> Path.join("fb-cp-reuse-#{System.unique_integer([:positive])}")

    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)

    %{base: base}
  end

  defp source_tarball(base, src_slug, hash, content) do
    path = Path.join([base, src_slug, "#{hash}.tar.gz"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    path
  end

  defp dep_path(base, dep_slug, hash),
    do: Path.join([base, dep_slug, "#{hash}.tar.gz"])

  test "links the dependent's artifact to the source tarball (relative symlink)", %{base: base} do
    source_tarball(base, "my_app", @hash, "the-real-tarball-bytes")
    dep = dep_path(base, "my_app_ingest", @hash)
    refute File.exists?(dep)

    assert :ok =
             ControlPlane.maybe_link_reused_artifact(
               "my_app_ingest",
               @hash,
               artifact_dir: base,
               artifact_source_slug: "my_app"
             )

    # The link exists and resolves to the source content.
    assert File.exists?(dep)
    assert {:ok, %File.Stat{type: :symlink}} = File.lstat(dep)
    assert File.read!(dep) == "the-real-tarball-bytes"

    # Relative, so it survives the artifact_dir moving.
    assert File.read_link!(dep) == "../my_app/#{@hash}.tar.gz"
  end

  test "is idempotent — a second call is a no-op, leaving a valid link", %{base: base} do
    source_tarball(base, "my_app", @hash, "payload")
    dep = dep_path(base, "my_app_ingest", @hash)

    opts = [artifact_dir: base, artifact_source_slug: "my_app"]
    assert :ok = ControlPlane.maybe_link_reused_artifact("my_app_ingest", @hash, opts)
    link_before = File.read_link!(dep)

    assert :ok = ControlPlane.maybe_link_reused_artifact("my_app_ingest", @hash, opts)
    assert File.read_link!(dep) == link_before
    assert File.read!(dep) == "payload"
  end

  test "no-op for a non-reuse project (no artifact_source_slug)", %{base: base} do
    assert :ok = ControlPlane.maybe_link_reused_artifact("wiki", @hash, artifact_dir: base)
    refute File.exists?(dep_path(base, "wiki", @hash))
  end

  test "no-op when source_slug equals the dependent slug", %{base: base} do
    source_tarball(base, "my_app", @hash, "x")

    assert :ok =
             ControlPlane.maybe_link_reused_artifact(
               "my_app",
               @hash,
               artifact_dir: base,
               artifact_source_slug: "my_app"
             )

    # The existing source file is left untouched, not turned into a self-link.
    assert {:ok, %File.Stat{type: :regular}} =
             File.lstat(dep_path(base, "my_app", @hash))
  end

  test "does not clobber an existing dependent artifact", %{base: base} do
    source_tarball(base, "my_app", @hash, "source-bytes")
    dep = dep_path(base, "my_app_ingest", @hash)
    File.mkdir_p!(Path.dirname(dep))
    File.write!(dep, "dependent-already-here")

    assert :ok =
             ControlPlane.maybe_link_reused_artifact(
               "my_app_ingest",
               @hash,
               artifact_dir: base,
               artifact_source_slug: "my_app"
             )

    # Left as the pre-existing regular file (not replaced by a symlink).
    assert {:ok, %File.Stat{type: :regular}} = File.lstat(dep)
    assert File.read!(dep) == "dependent-already-here"
  end

  test "no link created when the source tarball is absent (fails loudly later, not here)",
       %{base: base} do
    # No source file written. The helper is a no-op; the real miss surfaces at
    # ensure_artifact_on_disk downstream, not here.
    assert :ok =
             ControlPlane.maybe_link_reused_artifact(
               "my_app_ingest",
               @hash,
               artifact_dir: base,
               artifact_source_slug: "my_app"
             )

    refute File.exists?(dep_path(base, "my_app_ingest", @hash))
  end
end
