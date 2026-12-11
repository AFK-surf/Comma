defmodule SalixMeet.LarkSuiteDelivery do
  @moduledoc false

  alias SalixMeet.OwnerAttributionSnapshot

  @meet_url ~r|https://meet\.google\.com/[a-z]{3}-[a-z]{4}-[a-z]{3}(?:\?[^\s<>]*)?|iu
  @max_file_upload_bytes 30 * 1024 * 1024

  def generating_status_applicable?(state) do
    trim(state["status"]) == "done" and
      OwnerAttributionSnapshot.complete?(OwnerAttributionSnapshot.current(state))
  end

  def requested_meet_url(params) do
    case trim(params["meet_url"]) do
      "" ->
        {:ok, ""}

      raw ->
        case meet_urls(raw) do
          [url] when url == raw -> {:ok, url}
          _ -> {:error, :invalid_google_meet_url}
        end
    end
  end

  def message_urls(message) do
    text_urls = meet_urls(trim(message["text"]))

    link_urls =
      message
      |> Map.get("links", [])
      |> List.wrap()
      |> Enum.flat_map(&meet_urls(trim((&1 || %{})["url"])))

    Enum.uniq(text_urls ++ link_urls)
  end

  def thread_id(message),
    do: first_nonblank([message["thread_id"], message["root_id"]])

  def artifact_ref(metadata) when is_map(metadata) do
    size = metadata[:size] || metadata["size"]
    ref = stringify(metadata[:ref] || metadata["ref"] || %{})

    if is_integer(size) and size >= 0 and valid_blob_ref?(ref, size) do
      {:ok, size, ref}
    else
      {:error, :invalid_artifact_metadata}
    end
  end

  def artifact_ref(_metadata), do: {:error, :invalid_artifact_metadata}

  def artifact_delivery_intent(artifact, source_agent_id, blob_ref) do
    path = trim(artifact["path"])

    %{
      "status" => "ready",
      "artifact" => %{
        "path" => path,
        "filename" => first_nonblank([artifact["filename"], Path.basename(path)])
      },
      "source_agent_id" => trim(source_agent_id),
      "blob_ref" => stringify(blob_ref)
    }
  end

  def validate_artifact_delivery_intent(state, intent) do
    intent = stringify(intent)
    artifact = stringify(intent["artifact"] || %{})
    blob_ref = stringify(intent["blob_ref"] || %{})
    source_agent_id = trim(intent["source_agent_id"])
    expected_agent_id = trim(state["meeting_agent_id"])
    size = blob_ref["size"]

    cond do
      intent["status"] != "ready" ->
        {:error, :invalid_artifact_delivery_intent}

      trim(artifact["path"]) == "" ->
        {:error, :invalid_artifact_delivery_intent}

      trim(artifact["filename"]) == "" ->
        {:error, :invalid_artifact_delivery_intent}

      source_agent_id == "" or source_agent_id != expected_agent_id ->
        {:error, :invalid_artifact_delivery_intent}

      not is_integer(size) or size < 0 or size > @max_file_upload_bytes ->
        {:error, :invalid_artifact_delivery_intent}

      not valid_blob_ref?(blob_ref, size) ->
        {:error, :invalid_artifact_delivery_intent}

      true ->
        {:ok, artifact, source_agent_id, blob_ref}
    end
  end

  def delivery_checkpoint_status(%{"delivery_status" => status})
      when status in ["sent", "permission_notice_sent"],
      do: status

  def delivery_checkpoint_status(_result), do: "sent"

  defp valid_blob_ref?(ref, size) do
    ref["kind"] == "blob" and trim(ref["uuid"]) != "" and ref["size"] == size and
      trim(ref["hash"]) != ""
  end

  def meet_urls(text), do: Regex.scan(@meet_url, text) |> List.flatten() |> Enum.uniq()

  defp first_nonblank(values),
    do:
      Enum.find_value(values, "", fn value ->
        if(trim(value) == "", do: nil, else: trim(value))
      end)

  defp trim(nil), do: ""

  defp trim(value) when is_binary(value), do: String.trim(value)

  defp trim(value), do: value |> to_string() |> String.trim()

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)

  defp stringify(value), do: value
end
