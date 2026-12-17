defmodule Fusebox.MeilisearchSnapshot.PublisherTest do
  use ExUnit.Case, async: true

  alias Fusebox.MeilisearchSnapshot.Publisher

  describe "new_snapshot?/3" do
    test "true when the path differs from the last published" do
      state = %{last_path: "/s/a.snapshot", last_mtime: {{2026, 6, 5}, {0, 0, 0}}}
      assert Publisher.new_snapshot?("/s/b.snapshot", {{2026, 6, 5}, {0, 0, 0}}, state)
    end

    test "true when the mtime differs (same path re-snapshotted)" do
      state = %{last_path: "/s/a.snapshot", last_mtime: {{2026, 6, 5}, {0, 0, 0}}}
      assert Publisher.new_snapshot?("/s/a.snapshot", {{2026, 6, 6}, {0, 0, 0}}, state)
    end

    test "false when path and mtime both match (already published — no re-fan-out)" do
      mtime = {{2026, 6, 5}, {0, 0, 0}}
      state = %{last_path: "/s/a.snapshot", last_mtime: mtime}
      refute Publisher.new_snapshot?("/s/a.snapshot", mtime, state)
    end

    test "true on a fresh publisher (nil markers)" do
      state = %{last_path: nil, last_mtime: nil}
      assert Publisher.new_snapshot?("/s/a.snapshot", {{2026, 6, 5}, {0, 0, 0}}, state)
    end
  end

  describe "distribution_complete?/2" do
    test "complete when every peer verified" do
      assert Publisher.distribution_complete?(1, 1)
      assert Publisher.distribution_complete?(2, 2)
    end

    test "incomplete when any peer failed — next tick retries" do
      refute Publisher.distribution_complete?(0, 1)
      refute Publisher.distribution_complete?(1, 2)
    end

    test "incomplete with zero connected peers — a down peer at cut time must not freeze the snapshot single-host" do
      refute Publisher.distribution_complete?(0, 0)
    end
  end
end
