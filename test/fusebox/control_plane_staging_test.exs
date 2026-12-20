defmodule Fusebox.ControlPlaneStagingTest do
  use ExUnit.Case, async: true

  alias Fusebox.ControlPlane

  # /opt/fusebox-staging belongs to the fusebox role (it creates it, owned by
  # fusebox, so a deploy can mkdir under it). A deploy removes only what it
  # created: removing the whole base made every run of the role "fix" the host
  # again, and a host's state depended on whether its last deploy finished.
  test "removes the deploy's own staging directory and keeps the base" do
    base = Path.join(System.tmp_dir!(), "fb_staging_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(base) end)
    own = Path.join(base, String.duplicate("a", 64))
    File.mkdir_p!(Path.join(own, "bin"))

    assert :ok = ControlPlane.clean_staging(own)
    refute File.exists?(own)
    assert File.dir?(base)
  end
end
