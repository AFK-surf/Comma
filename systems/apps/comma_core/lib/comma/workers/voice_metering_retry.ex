defmodule Comma.Workers.VoiceMeteringRetry do
  @moduledoc """
  Durable Oban retry worker for failed `SalixVoice.charge/3` settlements.

  Preserves the exact idempotent `source_key`, `authorized_at`, `binding_version`,
  `owner_snapshot`, and metered `components` across node restarts or transient
  database failures so an admitted voice call is settled once and never double-charged.
  """

  use Oban.Worker,
    queue: :comma_external,
    max_attempts: 10,
    unique: [period: :infinity, fields: [:worker, :queue, :args]]

  require Logger

  @doc """
  Enqueues a durable retry job for a failed voice metering settlement.
  """
  @spec enqueue(map(), String.t()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(attrs, label) when is_map(attrs) do
    args = %{
      "source_key" => attrs[:source_key] || attrs["source_key"],
      "label" => to_string(label || "voice"),
      "attrs" => serialize_attrs(attrs)
    }

    Oban.insert(Comma.Oban, new(args))
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"attrs" => raw_attrs, "label" => label}})
      when is_map(raw_attrs) do
    case SystemsRuntime.get_env(:salix_voice, :metering_mod) do
      nil ->
        Logger.warning("voice metering retry deferred #{label}: billing adapter not configured")
        {:error, :billing_adapter_not_configured}

      mod ->
        attrs = deserialize_attrs(raw_attrs)

        case mod.charge(attrs) do
          :ok ->
            :ok

          {:ok, _} ->
            :ok

          {:unattributed, _} ->
            :ok

          {:error, reason} ->
            Logger.warning("voice metering retry failed #{label} #{inspect(reason)}")
            {:error, reason}

          _other ->
            :ok
        end
    end
  end

  defp serialize_attrs(attrs) do
    %{
      "source_key" => attrs[:source_key] || attrs["source_key"],
      "provider" => attrs[:provider] || attrs["provider"],
      "sku" => attrs[:sku] || attrs["sku"],
      "group_id" => attrs[:group_id] || attrs["group_id"],
      "tenant_id" => attrs[:tenant_id] || attrs["tenant_id"],
      "carrier" => encode_carrier(attrs[:carrier] || attrs["carrier"]),
      "key_id" => attrs[:key_id] || attrs["key_id"],
      "metered_at" => encode_datetime(attrs[:metered_at] || attrs["metered_at"]),
      "authorized_at" => encode_datetime(attrs[:authorized_at] || attrs["authorized_at"]),
      "binding_version" => attrs[:binding_version] || attrs["binding_version"],
      "owner_snapshot" => stringify_map(attrs[:owner_snapshot] || attrs["owner_snapshot"]),
      "components" =>
        Enum.map(attrs[:components] || attrs["components"] || [], fn comp ->
          %{
            "component" => comp[:component] || comp["component"],
            "meter_unit" => encode_unit(comp[:meter_unit] || comp["meter_unit"]),
            "quantity" => comp[:quantity] || comp["quantity"]
          }
        end)
    }
  end

  defp deserialize_attrs(raw) do
    %{
      source_key: raw["source_key"],
      provider: raw["provider"],
      sku: raw["sku"],
      group_id: raw["group_id"],
      tenant_id: raw["tenant_id"],
      carrier: decode_carrier(raw["carrier"]),
      key_id: raw["key_id"],
      metered_at: decode_datetime(raw["metered_at"]),
      authorized_at: decode_datetime(raw["authorized_at"]),
      binding_version: raw["binding_version"],
      owner_snapshot: raw["owner_snapshot"],
      components:
        Enum.map(raw["components"] || [], fn comp ->
          %{
            component: comp["component"],
            meter_unit: decode_unit(comp["meter_unit"]),
            quantity: comp["quantity"]
          }
        end)
    }
  end

  defp encode_datetime(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp encode_datetime(val) when is_binary(val), do: val
  defp encode_datetime(_), do: nil

  defp decode_datetime(val) when is_binary(val) do
    case DateTime.from_iso8601(val) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp decode_datetime(_), do: nil

  defp encode_carrier(nil), do: nil
  defp encode_carrier(val) when is_atom(val), do: Atom.to_string(val)
  defp encode_carrier(val) when is_binary(val), do: val
  defp encode_carrier(val), do: to_string(val)

  defp decode_carrier("ws"), do: :ws
  defp decode_carrier("twilio"), do: :twilio
  defp decode_carrier("signal"), do: :signal
  defp decode_carrier(val), do: val

  defp encode_unit(nil), do: "second"
  defp encode_unit(val) when is_atom(val), do: Atom.to_string(val)
  defp encode_unit(val) when is_binary(val), do: val
  defp encode_unit(val), do: to_string(val)

  defp decode_unit("second"), do: :second
  defp decode_unit("minute"), do: :minute
  defp decode_unit("token"), do: :token
  defp decode_unit("count"), do: :count
  defp decode_unit("byte"), do: :byte
  defp decode_unit(val) when is_binary(val), do: val
  defp decode_unit(_), do: :second

  defp stringify_map(map) when is_map(map) do
    Map.new(map, fn
      {k, %DateTime{} = v} -> {to_string(k), DateTime.to_iso8601(v)}
      {k, v} when is_map(v) -> {to_string(k), stringify_map(v)}
      {k, v} -> {to_string(k), v}
    end)
  end

  defp stringify_map(other), do: other
end
