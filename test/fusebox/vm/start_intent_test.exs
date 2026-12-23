defmodule Fusebox.VM.StartIntentTest do
  use ExUnit.Case, async: false

  alias Fusebox.VM.StartIntent

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "fusebox-start-intent-test-#{System.unique_integer([:positive])}"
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

  describe "record/clear round-trip" do
    test "records the start opts and lists them back as a pending intent" do
      opts = [
        image: "/var/lib/firecracker/images/build_agent_v1.ext4",
        env_file: "/etc/firecracker/build_agent.env",
        memory: 12_288,
        cpu: 4,
        ip: "10.1.1.11",
        persistent: true,
        sidecar_drive: "/var/lib/build_agent/cache/cache.ext4",
        boot_timeout: 180_000,
        console_logs: true
      ]

      assert :ok = StartIntent.record("build-agent-v1", opts)

      assert [intent] = StartIntent.list_pending()
      assert intent.name == "build-agent-v1"
      assert intent.attempts == 1
      # opts round-trip faithfully (atom keys, scalar values)
      assert intent.opts[:image] == opts[:image]
      assert intent.opts[:env_file] == opts[:env_file]
      assert intent.opts[:sidecar_drive] == opts[:sidecar_drive]
      assert intent.opts[:memory] == 12_288
      assert intent.opts[:persistent] == true
      # B-5179: a relaunch keeps the VM's console-forwarding decision.
      assert intent.opts[:console_logs] == true
    end

    test "clear/1 removes the intent" do
      assert :ok = StartIntent.record("wiki-v2", image: "/img.ext4")
      assert [_] = StartIntent.list_pending()
      assert :ok = StartIntent.clear("wiki-v2")
      assert [] = StartIntent.list_pending()
    end

    test "only the persisted scalar keys are kept (no junk leaks through)" do
      assert :ok = StartIntent.record("x-v1", image: "/img.ext4", callback_pid: self())
      assert [intent] = StartIntent.list_pending()
      refute Keyword.has_key?(intent.opts, :callback_pid)
    end
  end

  describe "attempt counter survives restarts" do
    test "record increments attempts against an existing intent" do
      assert :ok = StartIntent.record("m-v1", image: "/i.ext4")
      assert :ok = StartIntent.record("m-v1", image: "/i.ext4")
      assert :ok = StartIntent.record("m-v1", image: "/i.ext4")

      assert [%{attempts: 3}] = StartIntent.list_pending()
    end

    test "a fresh intent (after clear) restarts the counter at 1" do
      assert :ok = StartIntent.record("m-v1", image: "/i.ext4")
      assert :ok = StartIntent.record("m-v1", image: "/i.ext4")
      assert :ok = StartIntent.clear("m-v1")
      assert :ok = StartIntent.record("m-v1", image: "/i.ext4")

      assert [%{attempts: 1}] = StartIntent.list_pending()
    end
  end

  describe "decide/1 — relaunch vs abandon (pure)" do
    test "relaunches below the cap" do
      assert :relaunch = StartIntent.decide(1)
      assert :relaunch = StartIntent.decide(StartIntent.max_attempts() - 1)
    end

    test "abandons at/above the cap" do
      assert {:abandon, {:max_attempts_exceeded, _}} =
               StartIntent.decide(StartIntent.max_attempts())
    end
  end

  describe "abandon/2" do
    test "moves the live intent to a .failed marker so it is no longer pending" do
      assert :ok = StartIntent.record("dead-v1", image: "/i.ext4")
      assert :ok = StartIntent.abandon("dead-v1", {:max_attempts_exceeded, 5})

      # no longer returned as pending
      assert [] = StartIntent.list_pending()

      # but an explicit .failed marker is on disk (not a silent drop)
      failed =
        Path.join([
          Application.get_env(:fusebox, :instance_dir),
          "dead-v1",
          "start_intent.failed.json"
        ])

      assert File.exists?(failed)
    end
  end

  describe "staleness" do
    test "stale?/2 is true past the window, false within it" do
      now = ~U[2026-06-08 12:00:00Z]
      fresh = DateTime.to_iso8601(DateTime.add(now, -60, :second))
      old = DateTime.to_iso8601(DateTime.add(now, -7_200, :second))

      refute StartIntent.stale?(fresh, now)
      refute StartIntent.stale?(nil, now)
      assert StartIntent.stale?(old, now)
    end

    test "list_pending discards and deletes stale intents" do
      assert :ok = StartIntent.record("old-v1", [image: "/i.ext4"], ~U[2026-06-08 10:00:00Z])

      # 2h later the intent is stale
      assert [] =
               StartIntent.list_pending(
                 Application.get_env(:fusebox, :instance_dir),
                 ~U[2026-06-08 12:00:00Z]
               )

      path = StartIntent.path_for("old-v1")
      refute File.exists?(path)
    end
  end
end
