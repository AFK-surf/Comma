defmodule SalixVoice.MeteringSpool do
  @moduledoc """
  Pod-independent durable spool for voice metering intents when both Oban
  retry insertion and direct billing settlement fail simultaneously.

  Uses a pluggable backend (`:salix_voice, :metering_spool_backend`):
    * Production default (when `:salix_store, :s3_bucket` is configured):
      `SalixVoice.MeteringSpool.S3Backend`, storing entries in shared object
      storage under `"salix-voice/metering-spool/<sha256>.json"` so any
      replacement Pod can recover and settle after a Pod restart/eviction.
    * Development/test fallback: `SalixVoice.MeteringSpool.LocalBackend`,
      writing atomically (`tmp` + `File.rename/2`) to `:metering_spool_dir`.

  On startup and periodically (via `SystemsClock`), or on explicit `drain_once/0`,
  replays pending entries through `SalixVoice.settle_persisted/3` using the exact
  original `source_key`, `owner_snapshot`, `authorized_at`, `binding_version`,
  and `components`, deleting an entry only after durable Oban enqueue or direct
  settlement returns `:ok`.
  """

  use GenServer

  require Logger

  @callback put(key :: String.t(), payload :: binary()) :: :ok | {:error, term()}
  @callback list() :: {:ok, [String.t()]} | {:error, term()}
  @callback get(key :: String.t()) :: {:ok, binary()} | {:error, term()}
  @callback delete(key :: String.t()) :: :ok | {:error, term()}

  @default_drain_interval_ms 30_000

  defmodule S3Backend do
    @moduledoc false
    @behaviour SalixVoice.MeteringSpool

    @prefix "salix-voice/metering-spool/"

    @impl true
    def put(name, payload) when is_binary(name) and is_binary(payload) do
      case SalixStore.S3.put(@prefix <> name, payload, content_type: "application/json") do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end

    @impl true
    def list do
      list_pages(nil, MapSet.new(), [])
    end

    defp list_pages(token, seen_tokens, acc) do
      opts = if(is_binary(token) and token != "", do: [continuation_token: token], else: [])

      case SalixStore.S3.list(@prefix, opts) do
        {:ok, %{objects: objects} = page} ->
          page_keys =
            objects
            |> Enum.map(& &1.key)
            |> Enum.filter(&String.ends_with?(&1, ".json"))

          new_acc = acc ++ page_keys
          next = Map.get(page, :next)

          cond do
            not is_binary(next) or next == "" ->
              {:ok, Enum.sort(new_acc)}

            MapSet.member?(seen_tokens, next) ->
              Logger.error("voice metering spool S3 pagination repeated continuation token")
              {:error, :pagination_loop}

            true ->
              list_pages(next, MapSet.put(seen_tokens, next), new_acc)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end

    @impl true
    def get(key) when is_binary(key) do
      case SalixStore.S3.get(key, []) do
        {:ok, %{body: body}} when is_binary(body) -> {:ok, body}
        {:error, reason} -> {:error, reason}
      end
    end

    @impl true
    def delete(key) when is_binary(key) do
      case SalixStore.S3.delete(key, []) do
        :ok -> :ok
        {:error, :not_found} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defmodule LocalBackend do
    @moduledoc false
    @behaviour SalixVoice.MeteringSpool

    @impl true
    def put(name, payload) when is_binary(name) and is_binary(payload) do
      dir = SalixVoice.MeteringSpool.spool_dir()
      final_path = Path.join(dir, name)
      tmp_suffix = Base.encode16(SystemsRuntime.Proc.random_bytes(6), case: :lower)
      tmp_path = Path.join(dir, name <> "." <> tmp_suffix <> ".tmp")

      with :ok <- File.mkdir_p(dir),
           :ok <- File.write(tmp_path, payload),
           :ok <- File.rename(tmp_path, final_path) do
        :ok
      else
        {:error, reason} ->
          _ = File.rm(tmp_path)
          {:error, reason}
      end
    end

    @impl true
    def list do
      dir = SalixVoice.MeteringSpool.spool_dir()

      case File.ls(dir) do
        {:ok, names} ->
          paths =
            names
            |> Enum.filter(&String.ends_with?(&1, ".json"))
            |> Enum.sort()
            |> Enum.map(&Path.join(dir, &1))

          {:ok, paths}

        {:error, :enoent} ->
          {:ok, []}

        {:error, reason} ->
          {:error, reason}
      end
    end

    @impl true
    def get(path) when is_binary(path), do: File.read(path)

    @impl true
    def delete(path) when is_binary(path) do
      case File.rm(path) do
        :ok -> :ok
        {:error, :enoent} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Returns the configured local fallback spool directory."
  @spec spool_dir() :: String.t()
  def spool_dir do
    SystemsRuntime.get_env(:salix_voice, :metering_spool_dir) ||
      Path.join(System.tmp_dir!(), "salix_voice_metering_spool")
  end

  @doc "Returns the active spool storage backend."
  @spec backend() :: module()
  def backend do
    case SystemsRuntime.get_env(:salix_voice, :metering_spool_backend) do
      mod when is_atom(mod) and not is_nil(mod) ->
        mod

      _ ->
        if s3_configured?(), do: S3Backend, else: LocalBackend
    end
  end

  @doc "Lists pending spool entry keys/paths."
  @spec list_entries() :: [String.t()]
  def list_entries do
    case backend().list() do
      {:ok, entries} when is_list(entries) -> entries
      _ -> []
    end
  end

  @doc """
  Persists a voice metering intent to the configured spool backend so it
  survives `CallActor` termination and Pod replacement.
  """
  @spec persist(String.t(), map(), String.t()) :: :ok | {:error, term()}
  def persist(group_id, charge_attrs, label) when is_map(charge_attrs) do
    source_key = charge_attrs[:source_key] || charge_attrs["source_key"] || to_string(label)
    hash = Base.encode16(:crypto.hash(:sha256, to_string(source_key)), case: :lower)
    name = hash <> ".json"

    payload = %{
      "group_id" => group_id,
      "label" => to_string(label || "voice"),
      "attrs" => serialize_attrs(charge_attrs)
    }

    with {:ok, encoded} <- Jason.encode(payload) do
      backend().put(name, encoded)
    end
  rescue
    e -> {:error, {:exception, e}}
  end

  @doc """
  Replays all spooled metering intents once across all pages, deleting each
  entry only after `SalixVoice.settle_persisted/3` returns `:ok`.

  A failure on one entry (read, settlement, or delete) never blocks subsequent
  entries or later pages. Returns `:ok` when listing and all entries succeed,
  or `{:error, reason}` when listing fails or any entry encounters an error.
  """
  @spec drain_once() :: :ok | {:error, term()}
  def drain_once do
    case backend().list() do
      {:ok, entries} when is_list(entries) ->
        errors =
          Enum.reduce(entries, [], fn entry_key, acc ->
            case drain_entry(entry_key) do
              :ok -> acc
              {:error, err} -> [err | acc]
            end
          end)
          |> Enum.reverse()

        case errors do
          [] -> :ok
          _ -> {:error, {:partial_drain, errors}}
        end

      {:error, reason} ->
        :telemetry.execute(
          [:salix_voice, :metering, :spool_list_failed],
          %{count: 1},
          %{backend: inspect(backend())}
        )

        Logger.error("voice metering spool list failed reason=#{inspect(reason)}")
        {:error, reason}
    end
  end

  @impl GenServer
  def init(_opts) do
    schedule_drain()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:drain, state) do
    _ = drain_once()
    schedule_drain()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp s3_configured? do
    bucket = SystemsRuntime.get_env(:salix_store, :s3_bucket)
    is_binary(bucket) and String.trim(bucket) != ""
  end

  defp schedule_drain do
    auto_drain? =
      SystemsRuntime.get_env(
        :salix_voice,
        :metering_spool_auto_drain,
        not Code.ensure_loaded?(ExUnit)
      )

    interval =
      SystemsRuntime.get_env(:salix_voice, :metering_spool_drain_ms, @default_drain_interval_ms)

    if auto_drain? and is_integer(interval) and interval > 0 do
      SystemsClock.send_after(SystemsRuntime.Proc.self(), :drain, interval)
    end
  end

  defp drain_entry(entry_key) do
    mod = backend()

    with {:ok, raw} <- mod.get(entry_key),
         {:ok, %{"group_id" => group_id, "label" => label, "attrs" => raw_attrs}} <-
           Jason.decode(raw),
         attrs = deserialize_attrs(raw_attrs),
         :ok <- SalixVoice.settle_persisted(group_id, attrs, label) do
      case mod.delete(entry_key) do
        :ok ->
          :ok

        {:error, del_reason} ->
          :telemetry.execute(
            [:salix_voice, :metering, :spool_delete_failed],
            %{count: 1},
            %{backend: inspect(mod)}
          )

          Logger.error(
            "voice metering spool delete failed after settlement entry=#{entry_key} reason=#{inspect(del_reason)}"
          )

          {:error, {:delete_failed, entry_key, del_reason}}
      end
    else
      {:error, :enoent} ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "voice metering spool drain deferred entry=#{entry_key} reason=#{inspect(reason)}"
        )

        {:error, {:drain_failed, entry_key, reason}}

      other ->
        {:error, {:drain_failed, entry_key, other}}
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
            "component" => encode_component(comp[:component] || comp["component"]),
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
            component: decode_component(comp["component"]),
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
  defp decode_carrier("websocket"), do: :websocket
  defp decode_carrier("twilio"), do: :twilio
  defp decode_carrier("signal"), do: :signal
  defp decode_carrier(val), do: val

  defp encode_component(val) when is_atom(val), do: Atom.to_string(val)
  defp encode_component(val), do: val

  defp decode_component("model_seconds"), do: :model_seconds
  defp decode_component("carrier_seconds"), do: :carrier_seconds
  defp decode_component(val), do: val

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
