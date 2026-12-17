defmodule Fusebox.DB do
  @moduledoc """
  Thin wrapper around Mnesia for Fusebox persistent state.

  Handles:
  - Common read/write/select with retry on `{:aborted, :no_exists}`
  - Deploy-time reconnection via `:mnesia.change_config(:extra_db_nodes, [peer])`
  - Schema migrations via `Fusebox.DB.Migration`
  - Cluster health telemetry every 30s

  Tables (v1):
  - `fim_baseline` — file integrity baseline (path → sha256 + stat)
  - `ssh_auth_state` — SSH auth log byte offset + IP counters
  - `security_events` — security event history (ordered by timestamp)
  - `present_artifacts` — on-disk artifact inventory
  """

  use GenServer

  require Logger

  @health_interval_ms 30_000
  @retry_delay_ms 100
  @max_retries 5

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def read(table, key) do
    with_retry(fn ->
      :mnesia.sync_dirty(fn -> :mnesia.read(table, key) end)
    end)
  end

  def write(table, record) do
    with_retry(fn ->
      :mnesia.sync_dirty(fn -> :mnesia.write(table, record, :write) end)
    end)
  end

  def select(table, match_spec) do
    with_retry(fn ->
      :mnesia.sync_dirty(fn -> :mnesia.select(table, match_spec) end)
    end)
  end

  def delete(table, key) do
    with_retry(fn ->
      :mnesia.sync_dirty(fn -> :mnesia.delete(table, key, :write) end)
    end)
  end

  def all_keys(table) do
    with_retry(fn ->
      :mnesia.sync_dirty(fn -> :mnesia.all_keys(table) end)
    end)
  end

  def table_info(table, item) do
    :mnesia.table_info(table, item)
  end

  defp with_retry(fun, attempt \\ 1) do
    try do
      fun.()
    rescue
      ex in ArgumentError ->
        if attempt < @max_retries and Exception.message(ex) =~ "no_exists" do
          Logger.warning(
            "Fusebox.DB: table not synced, retrying (attempt #{attempt}/#{@max_retries})"
          )

          Process.sleep(@retry_delay_ms * attempt)
          with_retry(fun, attempt + 1)
        else
          reraise ex, __STACKTRACE__
        end
    end
  end

  @impl true
  def init(_opts) do
    configure_mnesia_dir()

    :mnesia.start()

    connect_peer()

    ensure_schema()

    Fusebox.DB.Migration.run()

    :mnesia.subscribe(:system)

    schedule_health()

    Logger.info("Fusebox.DB: Mnesia initialized", tables: Fusebox.DB.Migration.current_tables())

    {:ok, %{started_at: System.system_time(:second)}}
  end

  @impl true
  def handle_info(:health_tick, state) do
    emit_health_telemetry()
    schedule_health()
    {:noreply, state}
  end

  def handle_info({:mnesia_system_event, event}, state) do
    case event do
      {:mnesia_up, node} ->
        Logger.info("Fusebox.DB: peer mnesia_up", node: node)

      {:mnesia_down, node} ->
        Logger.warning("Fusebox.DB: peer mnesia_down", node: node)

      {:inconsistent_database, context, node} ->
        Logger.error("Fusebox.DB: inconsistent_database",
          context: context,
          node: node
        )

        :telemetry.execute(
          [:fusebox, :mnesia, :inconsistent],
          %{},
          %{context: context, node: node}
        )

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  defp connect_peer do
    peers = Node.list()

    if peers != [] do
      :mnesia.change_config(:extra_db_nodes, peers)
    else
      :ok
    end
  end

  defp configure_mnesia_dir do
    dir = System.get_env("MNESIA_DIR") || "/var/lib/fusebox/security"

    actual =
      try do
        File.mkdir_p!(dir)
        dir
      rescue
        File.Error ->
          tmp = Path.join(System.tmp_dir!(), "fusebox_mnesia_#{node()}")
          File.mkdir_p!(tmp)
          tmp
      end

    Application.put_env(:mnesia, :dir, to_charlist(actual))
  end

  defp ensure_schema do
    try do
      case :mnesia.system_info(:schema_type) do
        :disc_copies ->
          :ok

        _ ->
          :mnesia.change_table_copy_type(:schema, node(), :disc_copies)
      end
    catch
      :exit, _ ->
        :mnesia.create_schema([node()])
    end
  end

  defp schedule_health do
    Process.send_after(self(), :health_tick, @health_interval_ms)
  end

  defp emit_health_telemetry do
    tables = Fusebox.DB.Migration.current_tables()

    measurements =
      for table <- tables, into: %{} do
        try do
          count = :mnesia.table_info(table, :size)
          {table, %{record_count: count}}
        catch
          :exit, _ -> {table, %{record_count: -1}}
        end
      end

    :telemetry.execute(
      [:fusebox, :mnesia, :cluster_health],
      measurements,
      %{node: node(), peers: Node.list()}
    )
  rescue
    _ -> :ok
  end
end
