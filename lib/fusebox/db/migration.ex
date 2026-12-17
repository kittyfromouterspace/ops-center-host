defmodule Fusebox.DB.Migration do
  @moduledoc """
  Versioned Mnesia schema migrations for Fusebox.

  Each migration is an idempotent function that creates or transforms
  tables. Applied on startup via `run/0`. Safe to call repeatedly.
  """

  require Logger

  @current_version 1

  @tables [:fim_baseline, :ssh_auth_state, :security_events, :present_artifacts]

  def current_tables, do: @tables

  def run do
    ensure_version_table()
    version = get_version()

    if version < @current_version do
      Logger.info("Fusebox.DB.Migration: running migrations v#{version} → v#{@current_version}")

      for v <- (version + 1)..@current_version do
        apply_migration(v)
      end

      set_version(@current_version)
    end

    :ok
  end

  defp apply_migration(1) do
    create_table(:fim_baseline,
      attributes: [:path, :sha256, :mode, :uid, :gid, :size, :mtime],
      type: :set
    )

    create_table(:ssh_auth_state,
      attributes: [:host, :byte_offset, :ip_counters, :window_start],
      type: :set
    )

    create_table(:security_events,
      attributes: [:id, :source, :severity, :rule, :host, :timestamp, :metadata],
      index: [:severity, :source, :timestamp],
      type: :ordered_set
    )

    create_table(:present_artifacts,
      attributes: [:slug_hash, :slug, :hash, :size_bytes, :verified_at, :present],
      index: [:slug, :hash],
      type: :set
    )
  end

  defp create_table(name, opts) do
    attributes = Keyword.fetch!(opts, :attributes)
    type = Keyword.get(opts, :type, :set)
    index = Keyword.get(opts, :index, [])

    storage_type = detect_storage_type()

    mnesia_opts =
      [attributes: attributes, type: type] ++
        if(index != [], do: [index: index], else: []) ++
        [{storage_type, [node()]}]

    result = :mnesia.create_table(name, mnesia_opts)

    case result do
      {:atomic, :ok} ->
        :ok

      {:aborted, {:already_exists, ^name}} ->
        ensure_compatible(name, attributes, index)

      {:aborted, reason} ->
        Logger.error("Fusebox.DB.Migration: failed to create table",
          table: name,
          reason: inspect(reason)
        )
    end
  end

  def detect_storage_type do
    try do
      case :mnesia.system_info(:schema_type) do
        :disc_copies -> :disc_copies
        _ -> :ram_copies
      end
    catch
      :exit, _ -> :ram_copies
    end
  end

  defp ensure_compatible(table, expected_attrs, expected_index) do
    current_attrs = :mnesia.table_info(table, :attributes)
    current_index = :mnesia.table_info(table, :index)

    if current_attrs == expected_attrs do
      if current_index == expected_index do
        :ok
      else
        Logger.warning("Fusebox.DB.Migration: index mismatch for #{table}, transforming",
          expected: expected_index,
          current: current_index
        )

        :mnesia.wait_for_tables([table], 5000)
      end
    else
      Logger.warning("Fusebox.DB.Migration: schema mismatch for #{table}, transforming",
        expected: expected_attrs,
        current: current_attrs
      )

      :mnesia.wait_for_tables([table], 5000)

      :mnesia.transform_table(
        table,
        fn record ->
          old_vals = Tuple.to_list(record)
          old_count = length(old_vals)
          expected_count = length(expected_attrs) + 1

          if old_count == expected_count do
            List.to_tuple([table | old_vals])
          else
            padded = old_vals ++ List.duplicate(nil, max(0, expected_count - old_count))
            List.to_tuple([table | Enum.take(padded, expected_count)])
          end
        end,
        expected_attrs
      )
    end
  end

  defp ensure_version_table do
    storage_type = detect_storage_type()

    result =
      :mnesia.create_table(
        :db_schema_version,
        [{storage_type, [node()]}] ++
          [attributes: [:key, :version], type: :set]
      )

    case result do
      {:aborted, {:already_exists, :db_schema_version}} -> :ok
      {:atomic, :ok} -> :ok
    end
  end

  defp get_version do
    try do
      case :mnesia.sync_dirty(fn -> :mnesia.read(:db_schema_version, :version) end) do
        [{:db_schema_version, :version, v}] when is_integer(v) -> v
        [] -> 0
      end
    catch
      :exit, _ -> 0
    end
  end

  defp set_version(v) do
    :mnesia.sync_dirty(fn ->
      :mnesia.write(:db_schema_version, {:db_schema_version, :version, v}, :write)
    end)
  end
end
