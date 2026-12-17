defmodule Fusebox.Security.Event do
  @moduledoc """
  Security event struct for the host-level security monitoring pipeline.

  Manifest §3.6 contract:
  - source: which detector produced this event
  - severity: critical / warning / info
  - rule: human-readable rule name
  - message: human-readable description
  - host: server name
  - timestamp: when the event occurred
  - metadata: detector-specific details (Falco output_fields, scan details, etc.)
  """

  @enforce_keys [:source, :severity, :rule, :message, :host, :timestamp]
  defstruct [:source, :severity, :rule, :message, :host, :timestamp, metadata: %{}]

  @type source ::
          :falco
          | :process_scan
          | :network_scan
          | :fim
          | :ssh_auth
          | :config_drift

  @type severity :: :critical | :warning | :info

  @type t :: %__MODULE__{
          source: source(),
          severity: severity(),
          rule: String.t(),
          message: String.t(),
          host: String.t(),
          timestamp: DateTime.t(),
          metadata: map()
        }

  @spec from_falco(map()) :: t()
  def from_falco(payload) when is_map(payload) do
    %__MODULE__{
      source: :falco,
      severity: parse_priority(payload["priority"]),
      rule: payload["rule"] || "unknown",
      message: payload["output"] || "",
      host: hostname(),
      timestamp: parse_time(payload["time"]),
      metadata: %{
        falco_output_fields: payload["output_fields"] || %{},
        falco_tags: payload["tags"] || [],
        falco_hostname: payload["hostname"] || "",
        falco_source: payload["source"] || ""
      }
    }
  end

  defp parse_priority("Critical"), do: :critical
  defp parse_priority("Warning"), do: :warning
  defp parse_priority("Informational"), do: :info
  defp parse_priority("Debug"), do: :info
  defp parse_priority(_), do: :info

  defp parse_time(nil), do: DateTime.utc_now()

  defp parse_time(time_string) when is_binary(time_string) do
    case DateTime.from_iso8601(time_string) do
      {:ok, dt, _offset} -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp parse_time(_), do: DateTime.utc_now()

  defp hostname do
    :inet.gethostname()
    |> elem(1)
    |> to_string()
  end

  @spec to_json(t()) :: map()
  def to_json(%__MODULE__{} = event) do
    %{
      "source" => to_string(event.source),
      "severity" => to_string(event.severity),
      "rule" => event.rule,
      "message" => event.message,
      "host" => event.host,
      "timestamp" => DateTime.to_iso8601(event.timestamp),
      "metadata" => event.metadata
    }
  end
end
