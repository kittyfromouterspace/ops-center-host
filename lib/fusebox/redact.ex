defmodule Fusebox.Redact do
  @moduledoc """
  Keeps secrets out of logs (B-5166).

  The control plane's RPC options carry a project's secrets: `bundle_map`
  (the sealed bundle's values), `env_content` (the whole env file) and
  `boot_token`. A process that holds them and crashes prints its state, its
  last message, its exit reason and, in a supervisor report, its start
  arguments. On 2026-12-22 a VM that could not start wrote a project's
  bundle into the log store three times that way.

  `redact/1` walks any term and replaces the value of every sensitive key,
  in keyword lists, maps and structs, with `"[REDACTED]"`. `log_filter/2`
  is a `:logger` primary filter that applies it to every log event before
  Elixir's translator and every handler see the event, so no crash report
  on this host can carry those values, whichever process crashed.

  Values that are not under a key (a bare string argument in a stacktrace)
  are not detected: pass secrets in keyword options, never positionally.
  """

  @redacted "[REDACTED]"

  @sensitive ~w(bundle_map bundle env_content boot_token token cookie password
                secret private_key)

  @sensitive_atoms Enum.map(@sensitive, &String.to_atom/1)

  @filter_id :fusebox_redact

  @doc "The term with the value of every sensitive key replaced."
  @spec redact(term()) :: term()
  def redact(term)

  def redact(list) when is_list(list), do: redact_list(list)

  def redact(%{__struct__: mod} = struct) when is_atom(mod) do
    struct
    |> Map.from_struct()
    |> redact_map()
    |> then(&Map.merge(struct, &1))
  end

  def redact(%{} = map), do: redact_map(map)

  def redact(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> redact_list() |> List.to_tuple()
  end

  def redact(other), do: other

  # A `{key, value}` element is a keyword/proplist pair: keep the key, check
  # it. Improper lists (iodata tails) are walked as far as they go.
  defp redact_list([{key, value} | rest]) when is_atom(key) or is_binary(key),
    do: [{key, redact_value(key, value)} | redact_list(rest)]

  defp redact_list([head | rest]), do: [redact(head) | redact_list(rest)]
  defp redact_list([]), do: []
  defp redact_list(tail), do: redact(tail)

  defp redact_map(map) do
    Map.new(map, fn {key, value} -> {key, redact_value(key, value)} end)
  end

  defp redact_value(key, _value) when key in @sensitive_atoms, do: @redacted
  defp redact_value(key, _value) when key in @sensitive, do: @redacted
  defp redact_value(_key, value), do: redact(value)

  # B-5179: free text (a guest's console line). Best effort, by pattern.
  @ansi ~r/\e(?:\[[0-9;?]*[ -\/]*[@-~]|\][^\a\e]*(?:\a|\e\\)|[@-Z\\-_])/
  @controls ~r/[\x00-\x08\x0B-\x1F\x7F]/
  @key_words "pass(?:word|wd|phrase)?|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|credentials?|cookie|session[_-]?id|dsn|database_url"
  # KEY=value, KEY: value, "key": "value" — the key may carry prefixes
  # (DB_PASSWORD, client_secret, secret_key_base).
  @kv Regex.compile!(
        ~S<(?i)((?:^|[^A-Za-z0-9])["']?[A-Za-z0-9_.-]*(?:> <>
          @key_words <>
          ~S<)[A-Za-z0-9_.-]*["']?\s*[:=]\s*)("[^"]*"|'[^']*'|[^\s,;}&]+)>
      )
  @auth ~r/(?i)(authorization:\s*(?:bearer|basic|token)\s+)\S+/
  @url_password ~r/([a-z][a-z0-9+.-]*:\/\/[^\s:\/@]+:)[^\s@\/]+(@)/i
  @tokens [
    ~r/eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}/,
    ~r/\bgh[pousr]_[A-Za-z0-9]{30,}/,
    ~r/\bgithub_pat_[A-Za-z0-9_]{30,}/,
    ~r/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/,
    ~r/\bsk-[A-Za-z0-9_-]{20,}/,
    ~r/\bxox[abprs]-[A-Za-z0-9-]{10,}/
  ]
  @pem_or_blob ~r/^\s*(?:-----BEGIN [A-Z ]*PRIVATE KEY-----.*|[A-Za-z0-9+\/]{60,}={0,2})\s*$/

  @doc """
  A line of free text (a guest's console output) with ANSI escapes and
  control characters removed and secret-looking values replaced by
  `"[REDACTED]"`: values after sensitive keys, `Authorization` headers,
  passwords in URLs, common token shapes and PEM/base64 key lines.

  Best effort: a secret printed with no recognisable key or shape passes.
  """
  @spec redact_line(String.t()) :: String.t()
  def redact_line(line) when is_binary(line) do
    line = line |> String.replace(@ansi, "") |> String.replace(@controls, "")

    if Regex.match?(@pem_or_blob, line) do
      @redacted
    else
      line
      |> then(&Regex.replace(@auth, &1, "\\1#{@redacted}"))
      |> then(&Regex.replace(@url_password, &1, "\\1#{@redacted}\\2"))
      |> then(&Regex.replace(@kv, &1, fn _, key, value -> key <> quoted_redacted(value) end))
      |> then(fn l -> Enum.reduce(@tokens, l, &Regex.replace(&1, &2, @redacted)) end)
    end
  end

  defp quoted_redacted("\"" <> _), do: ~s("#{@redacted}")
  defp quoted_redacted(_), do: @redacted

  @doc """
  `:logger` primary filter: redacts the event's report or format arguments.
  Never drops an event and never raises (a raising filter is removed by
  `:logger`).
  """
  @spec log_filter(:logger.log_event(), term()) :: :logger.log_event()
  def log_filter(%{msg: {:report, report}} = event, _extra) do
    %{event | msg: {:report, redact(report)}}
  rescue
    _ -> event
  end

  def log_filter(%{msg: {format, args}} = event, _extra) when is_list(args) do
    %{event | msg: {format, redact(args)}}
  rescue
    _ -> event
  end

  def log_filter(event, _extra), do: event

  @doc """
  Installs `log_filter/2` as the FIRST primary filter, ahead of Elixir's
  translator, which otherwise turns the raw report into text first.
  """
  @spec install() :: :ok
  def install do
    filter = {&__MODULE__.log_filter/2, []}
    %{filters: filters} = :logger.get_primary_config()
    rest = Keyword.delete(filters, @filter_id)
    :ok = :logger.set_primary_config(:filters, [{@filter_id, filter} | rest])
  end
end
