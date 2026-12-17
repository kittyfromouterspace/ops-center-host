defmodule Fusebox.ApplicationTest do
  # async: false — mutates the global :fusebox app env (:running_artifact_hash).
  use ExUnit.Case, async: false

  alias Fusebox.Application, as: App

  # B-097 #7: observed_version for the bare-metal fusebox slug must reflect
  # the release this BEAM is RUNNING, captured once at boot — not a fresh
  # read of /etc/fusebox/deployed_hash, which the deploy writes when it
  # *stages* a release before the (load-gated) self-restart. The 2026-06-08
  # "version switch stuck" was exactly this: deployed_hash=new, daemon still
  # running old, heartbeat falsely reported converged.

  setup do
    prev = Application.get_env(:fusebox, :running_artifact_hash)
    on_exit(fn -> Application.put_env(:fusebox, :running_artifact_hash, prev) end)
    :ok
  end

  defp tmp_file(contents) do
    path = Path.join(System.tmp_dir!(), "deployed_hash_#{System.unique_integer([:positive])}")
    File.write!(path, contents)
    on_exit(fn -> File.rm(path) end)
    path
  end

  describe "capture_running_artifact_hash/1" do
    test "captures the trimmed hash into app env" do
      path = tmp_file("abc123def456\n")

      assert "abc123def456" == App.capture_running_artifact_hash(path)
      assert Application.get_env(:fusebox, :running_artifact_hash) == "abc123def456"
    end

    test "blank file → nil" do
      path = tmp_file("   \n")
      assert is_nil(App.capture_running_artifact_hash(path))
      assert is_nil(Application.get_env(:fusebox, :running_artifact_hash))
    end

    test "missing file → nil" do
      path = Path.join(System.tmp_dir!(), "nope_#{System.unique_integer([:positive])}")
      assert is_nil(App.capture_running_artifact_hash(path))
    end

    test "a staged file change AFTER boot does NOT change the captured running hash (the core B-097 #7 property)" do
      path = tmp_file("oldhash\n")
      assert "oldhash" == App.capture_running_artifact_hash(path)

      # The deploy stages a new release: it overwrites deployed_hash...
      File.write!(path, "newhash\n")

      # ...but the running BEAM did NOT restart, so the captured value — what
      # the heartbeat reports as observed_version — must still be the OLD
      # hash. (Pre-fix, a per-heartbeat read here returned "newhash" →
      # phantom convergence.) Only a restart (re-running capture) flips it.
      assert Application.get_env(:fusebox, :running_artifact_hash) == "oldhash"

      # Simulate the restart re-running the boot capture:
      assert "newhash" == App.capture_running_artifact_hash(path)
      assert Application.get_env(:fusebox, :running_artifact_hash) == "newhash"
    end
  end
end
