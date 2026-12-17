defmodule Fusebox.AutostartTest do
  use ExUnit.Case, async: false

  alias Fusebox.VM.StartIntent

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "fusebox-autostart-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    prev = Application.get_env(:fusebox, :instance_dir)
    Application.put_env(:fusebox, :instance_dir, dir)

    on_exit(fn ->
      File.rm_rf(dir)

      if prev,
        do: Application.put_env(:fusebox, :instance_dir, prev),
        else: Application.delete_env(:fusebox, :instance_dir)
    end)

    %{dir: dir}
  end

  describe "recover_interrupted_starts/1 (B-097 #3)" do
    test "turns a fresh pending intent into a faithful relaunch map" do
      :ok =
        StartIntent.record("build-agent-v1", image: "/i.ext4", env_file: "/e.env", memory: 12_288)

      assert [vm] = Fusebox.Autostart.recover_interrupted_starts([])
      assert vm.name == "build-agent-v1"
      assert vm.source == :intent
      assert vm.opts[:image] == "/i.ext4"
      # the full opts ride along so env/sidecar survive the relaunch
      assert vm.opts[:env_file] == "/e.env"
      assert vm.opts[:memory] == 12_288
    end

    test "skips an intent whose VM is already running (adopted/fresh-started)" do
      :ok = StartIntent.record("wiki-v1", image: "/i.ext4")
      assert [] = Fusebox.Autostart.recover_interrupted_starts(["wiki-v1"])
    end

    test "abandons (does not relaunch) an intent past the attempt cap" do
      # Drive the attempt counter to the cap by re-recording.
      for _ <- 1..StartIntent.max_attempts(),
          do: StartIntent.record("doomed-v1", image: "/i.ext4")

      assert [] = Fusebox.Autostart.recover_interrupted_starts([])

      # explicit failure marker, not a silent drop
      failed =
        Path.join([
          Application.get_env(:fusebox, :instance_dir),
          "doomed-v1",
          "start_intent.failed.json"
        ])

      assert File.exists?(failed)
      assert [] = StartIntent.list_pending()
    end

    test "no pending intents → nothing to start" do
      assert [] = Fusebox.Autostart.recover_interrupted_starts([])
    end
  end
end
