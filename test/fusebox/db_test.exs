defmodule Fusebox.DBTest do
  use ExUnit.Case, async: false

  alias Fusebox.DB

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

  describe "write/2 and read/2" do
    test "writes and reads a record to fim_baseline" do
      record = {:fim_baseline, "/etc/passwd", "abc123", 0o644, 0, 0, 1234, 1000}
      assert DB.write(:fim_baseline, record) == :ok
      assert DB.read(:fim_baseline, "/etc/passwd") == [record]
    end

    test "returns empty list for missing key" do
      assert DB.read(:fim_baseline, "/nonexistent") == []
    end
  end

  describe "delete/2" do
    test "deletes a record" do
      record = {:fim_baseline, "/tmp/test", "hash", 0o600, 0, 0, 100, 500}
      DB.write(:fim_baseline, record)
      assert DB.delete(:fim_baseline, "/tmp/test") == :ok
      assert DB.read(:fim_baseline, "/tmp/test") == []
    end
  end

  describe "select/2" do
    test "selects records with a match spec" do
      r1 = {:security_events, 1, :falco, :warning, "test_rule", "host1", 1000, %{}}
      r2 = {:security_events, 2, :process_scan, :info, "other_rule", "host1", 2000, %{}}

      DB.write(:security_events, r1)
      DB.write(:security_events, r2)

      match_spec = [
        {{:security_events, :_, :falco, :_, :_, :_, :_, :_}, [], [:"$_"]}
      ]

      result = DB.select(:security_events, match_spec)
      assert r1 in result
      refute r2 in result
    end
  end

  describe "all_keys/1" do
    test "returns all keys in a table" do
      DB.write(:fim_baseline, {:fim_baseline, "/a", "h1", 0o644, 0, 0, 1, 1})
      DB.write(:fim_baseline, {:fim_baseline, "/b", "h2", 0o644, 0, 0, 2, 2})

      keys = DB.all_keys(:fim_baseline)
      assert "/a" in keys
      assert "/b" in keys
    end
  end

  describe "Migration" do
    test "run/0 is idempotent" do
      Fusebox.DB.Migration.run()
      Fusebox.DB.Migration.run()

      assert :mnesia.table_info(:fim_baseline, :attributes) ==
               [:path, :sha256, :mode, :uid, :gid, :size, :mtime]
    end

    test "creates all four tables with persistent storage" do
      storage = Fusebox.DB.Migration.detect_storage_type()

      for table <- [:fim_baseline, :ssh_auth_state, :security_events, :present_artifacts] do
        actual = :mnesia.table_info(table, :storage_type)
        assert actual == storage, "#{table} expected #{storage}, got #{inspect(actual)}"
      end
    end

    test "tracks version in db_schema_version table" do
      version =
        :mnesia.sync_dirty(fn ->
          case :mnesia.read(:db_schema_version, :version) do
            [{:db_schema_version, :version, v}] -> v
            [] -> nil
          end
        end)

      assert version == 1
    end
  end
end
