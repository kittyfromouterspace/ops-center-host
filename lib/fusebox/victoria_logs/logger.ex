defmodule Fusebox.VictoriaLogs.Logger do
  @moduledoc """
  Erlang :logger handler that captures info+ logs, enriches with
  service/host/module metadata, and ships to LogShipper.

  Includes a recursion guard via Process.get(:victoria_logs_shipping)
  to prevent infinite loops when log shipping itself generates logs.
  """

  @behaviour :logger_handler

  @doc false
  @impl :logger_handler
  def adding_handler(config) do
    {:ok, config}
  end

  @doc false
  @impl :logger_handler
  def removing_handler(_config) do
    :ok
  end

  @doc false
  @impl :logger_handler
  def changing_config(_set_or_update, _old_config, new_config) do
    {:ok, new_config}
  end

  @doc false
  @impl :logger_handler
  def log(%{level: level, msg: msg, meta: meta}, _config) do
    min_level = Application.get_env(:fusebox, __MODULE__, []) |> Keyword.get(:level, :info)

    if Logger.compare_levels(level, min_level) in [:gt, :eq] do
      # Recursion guard: don't ship logs generated during log shipping
      if !Process.get(:victoria_logs_shipping) do
        entry = build_entry(level, msg, meta)
        Fusebox.VictoriaLogs.LogShipper.push(entry)
      end
    end
  end

  @doc false
  # Public for tests (B-5166).
  def build_entry(level, msg, meta) do
    message = format_message(msg)

    %{
      "_msg" => message,
      "_time" => format_timestamp(meta),
      "level" => to_string(level),
      "service" => "fusebox",
      "host" => to_string(node()),
      "module" => format_mfa(meta)
    }
    |> maybe_add_metadata(meta)
  end

  defp format_message({:string, msg}), do: IO.chardata_to_string(msg)

  # B-5166: Elixir's translator keeps the RAW report and adds its text as
  # :elixir_translation. Ship the text; inspecting the report shipped the
  # crashed process's whole state. Anything else is redacted first
  # (Fusebox.Redact's primary filter already ran; this guards a handler
  # reached some other way).
  defp format_message({:report, %{elixir_translation: text}}), do: IO.chardata_to_string(text)

  defp format_message({:report, [{:elixir_translation, text} | _]}),
    do: IO.chardata_to_string(text)

  defp format_message({:report, report}), do: inspect(Fusebox.Redact.redact(report))

  defp format_message({format, args}) when is_list(args) do
    :io_lib.format(format, Fusebox.Redact.redact(args)) |> IO.chardata_to_string()
  end

  defp format_message(msg) when is_binary(msg), do: msg
  defp format_message(msg), do: inspect(msg)

  defp format_timestamp(%{time: time}) do
    time
    |> DateTime.from_unix!(:microsecond)
    |> DateTime.to_iso8601()
  rescue
    _ -> DateTime.utc_now() |> DateTime.to_iso8601()
  end

  defp format_timestamp(_), do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp format_mfa(%{mfa: {m, f, a}}), do: "#{inspect(m)}.#{f}/#{a}"
  defp format_mfa(%{module: m}), do: inspect(m)
  defp format_mfa(_), do: "unknown"

  # B-1740: the metadata that makes a line answerable. Before, only six keys
  # shipped, so e.g. "Fusebox.ControlPlane apply_config ok" arrived without
  # saying WHICH project. Values are converted safely: a tuple `reason` must
  # never crash the handler (:logger removes a handler that raises, which
  # would silently stop ALL fusebox log shipping).
  @shipped_metadata [
    :vm,
    :peer,
    :action,
    :command,
    :path,
    :exit_code,
    :slug,
    :project,
    :project_slug,
    :server,
    :placement,
    :placement_name,
    :release,
    :release_name,
    :artifact,
    :target,
    :reason,
    :error,
    :result,
    :ip
  ]

  @doc false
  def maybe_add_metadata(entry, meta) do
    meta
    |> Map.take(@shipped_metadata)
    |> Enum.reduce(entry, fn {k, v}, acc ->
      Map.put(acc, to_string(k), field_value(v))
    end)
  end

  defp field_value(v) when is_binary(v), do: String.slice(v, 0, 2_000)
  defp field_value(v) when is_atom(v) or is_number(v), do: to_string(v)

  defp field_value(v),
    do:
      v
      |> Fusebox.Redact.redact()
      |> inspect(limit: 50, printable_limit: 500)
      |> String.slice(0, 2_000)
end
