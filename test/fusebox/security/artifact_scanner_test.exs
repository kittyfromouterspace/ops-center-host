defmodule Fusebox.Security.ArtifactScannerTest do
  # async: false — shared Mnesia schema, same as DBTest.
  use ExUnit.Case, async: false

  alias Fusebox.DB
  alias Fusebox.Security.ArtifactScanner

  # 2026-06-07 incident: the stale sweep keyed its lookup AND its tombstone
  # write on the raw artifact hash while the table is keyed by
  # slug_hash_key(slug, hash). Every on-disk artifact got a duplicate
  # `present: false` tombstone every 60s tick; the inventory POST carried
  # both rows; OpsCenter stripped + re-added present_on_servers each cycle;
  # the updated_at churn defeated ArtifactGc's grace gate; the stores grew
  # to 381/615 GB and saturated the Patroni leader's disk.

  setup do
    :mnesia.start()
    :mnesia.change_table_copy_type(:schema, node(), :disc_copies)
    Fusebox.DB.Migration.run()

    on_exit(fn ->
      for table <- [
            :fim_baseline,
            :ssh_auth_state,
            :security_events,
            :present_artifacts,
            :db_schema_version
          ] do
        try do
          :mnesia.delete_table(table)
        catch
          :exit, _ -> :ok
        end
      end

      try do
        :mnesia.delete_schema([node()])
      catch
        :exit, _ -> :ok
      end

      # Restore a pristine empty schema: later async:false modules
      # (e.g. PeriodicScannerTest) assume app-boot tables exist.
      # Leaving the schema deleted makes suite outcome order-dependent.
      try do
        :mnesia.change_table_copy_type(:schema, node(), :disc_copies)
        Fusebox.DB.Migration.run()
      catch
        :exit, _ -> :ok
      end
    end)

    :ok
  end

  # Mirror of the module's private slug_hash_key/2.
  defp key_for(slug, hash) do
    :crypto.hash(:sha256, "#{slug}:#{hash}")
    |> Base.encode16(case: :lower)
    |> String.slice(0, 16)
  end

  defp rows do
    DB.select(:present_artifacts, [
      {{:present_artifacts, :_, :_, :_, :_, :_, :_}, [], [:"$_"]}
    ])
  end

  describe "scan/0 stale sweep" do
    test "a present row whose file is gone is tombstoned UNDER ITS OWN KEY — no duplicate row" do
      slug = "my_app"
      hash = String.duplicate("a", 64)
      key = key_for(slug, hash)

      # Seed a row claiming the artifact is present. The test host has no
      # /var/lib/firecracker/artifacts, so scan/0 sees an empty disk and
      # must tombstone this row.
      DB.write(
        :present_artifacts,
        {:present_artifacts, key, slug, hash, 123, System.system_time(:second), true}
      )

      assert :ok = ArtifactScanner.scan()

      assert [{:present_artifacts, ^key, ^slug, ^hash, 0, 0, false}] = rows()
    end

    test "repeated scans do not accumulate rows (the pre-fix behavior added one per tick)" do
      slug = "ops_center"
      hash = String.duplicate("b", 64)
      key = key_for(slug, hash)

      DB.write(
        :present_artifacts,
        {:present_artifacts, key, slug, hash, 9, System.system_time(:second), true}
      )

      assert :ok = ArtifactScanner.scan()
      assert :ok = ArtifactScanner.scan()
      assert :ok = ArtifactScanner.scan()

      assert length(rows()) == 1
    end
  end

  describe "scan/0 poisoned-row cleanup" do
    test "rows keyed by the raw hash (pre-fix tombstones) are deleted" do
      slug = "my_app"
      hash = String.duplicate("c", 64)
      key = key_for(slug, hash)

      # A legitimate row and a poisoned duplicate keyed by the raw hash —
      # exactly what the pre-2026-06-07 sweep produced.
      DB.write(
        :present_artifacts,
        {:present_artifacts, key, slug, hash, 7, System.system_time(:second), true}
      )

      DB.write(:present_artifacts, {:present_artifacts, hash, slug, hash, 0, 0, false})

      assert :ok = ArtifactScanner.scan()

      keys = rows() |> Enum.map(&elem(&1, 1))
      assert hash not in keys
      assert key in keys
      assert length(keys) == 1
    end
  end

  describe "inventory/0" do
    test "maps rows to the report shape" do
      slug = "wiki"
      hash = String.duplicate("d", 64)
      key = key_for(slug, hash)
      now = System.system_time(:second)

      DB.write(:present_artifacts, {:present_artifacts, key, slug, hash, 42, now, true})

      assert [%{slug: ^slug, hash: ^hash, size_bytes: 42, verified_at: ^now, present: true}] =
               ArtifactScanner.inventory()
    end
  end
end
