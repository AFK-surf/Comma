defmodule SalixMedia.VideoGen do
  @moduledoc """
  Video generation client with Willow-compatible Seedance task polling.

  A missing/unknown provider preserves the old Salix mock endpoint
  (`/v1/videos/generations`). `seedance`/`ark` providers use
  `/contents/generations/tasks`, poll to completion, then download the mp4 and
  return its raw bytes for the agent VFS writer.
  """

  @behaviour SalixMedia

  alias SalixMedia.HTTP

  @video_receive_timeout_ms 600_000

  @impl true
  def generate(prompt, opts \\ []) do
    provider = HTTP.provider_config(opts)

    case normalize_provider(provider.provider) do
      "seedance" ->
        seedance(prompt, opts)

      _ when provider.credential_scope == "tenant" ->
        {:error, :unsupported_private_media_provider}

      _ ->
        legacy(prompt, opts)
    end
  end

  defp legacy(prompt, opts) do
    body =
      %{"prompt" => prompt}
      |> put_if("duration", Keyword.get(opts, :duration))
      |> put_if("resolution", Keyword.get(opts, :resolution))
      |> put_if("model", Keyword.get(opts, :model))

    request_opts =
      opts
      |> Keyword.take([:max_response_bytes, :receive_timeout, :retry, :return_error_body])
      |> Keyword.put_new(:receive_timeout, @video_receive_timeout_ms)
      |> Keyword.put_new(:retry, false)

    with {:ok, resp} <- HTTP.post("/v1/videos/generations", body, request_opts) do
      parse_legacy(resp)
    end
  end

  @doc "Whether the configured provider exposes submit and status operations."
  def asynchronous?(opts) do
    opts |> HTTP.provider_config() |> async_provider() == :ok
  end

  @doc "Submits an asynchronous Seedance job and returns its provider task ID."
  @spec submit(String.t(), keyword()) :: {:ok, %{provider_task_id: String.t()}} | {:error, term()}
  def submit(prompt, opts) do
    provider = HTTP.provider_config(opts)

    case async_provider(provider) do
      :ok -> submit_seedance(prompt, opts, provider)
      {:error, _} = error -> error
    end
  end

  defp submit_seedance(prompt, opts, provider) do
    body =
      %{
        "model" => provider.model,
        "content" => seedance_content(prompt, Keyword.get(opts, :input_images, []))
      }
      |> put_if("resolution", Keyword.get(opts, :resolution))
      |> put_if("ratio", Keyword.get(opts, :ratio))
      |> put_if("duration", Keyword.get(opts, :duration))
      |> put_if("seed", Keyword.get(opts, :seed))
      |> put_if("generate_audio", Keyword.get(opts, :generate_audio))
      |> put_if("watermark", Keyword.get(opts, :watermark))

    case HTTP.post(tasks_url(provider), body,
           provider: provider,
           receive_timeout: opts[:receive_timeout] || @video_receive_timeout_ms,
           retry: Keyword.get(opts, :retry, false)
         ) do
      {:ok, %{"id" => id}} when is_binary(id) and byte_size(id) > 0 ->
        {:ok, %{provider_task_id: id}}

      {:ok, %{"error" => %{"message" => msg}}} ->
        {:error, {:provider, msg}}

      {:ok, other} ->
        {:error, {:bad_response, other}}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Reads a Seedance job once using the same provider config as `submit/2`.
  Returns `{:failed, reason}` when the provider reports a terminal failure.
  Query failures and unusable responses return `{:error, reason}`.
  """
  @spec status(String.t(), keyword()) ::
          :pending | {:succeeded, map()} | {:failed, term()} | {:error, term()}
  def status(task_id, opts) when is_binary(task_id) and byte_size(task_id) > 0 do
    provider = HTTP.provider_config(opts)
    url = tasks_url(provider) <> "/" <> URI.encode(task_id, &URI.char_unreserved?/1)

    with :ok <- async_provider(provider),
         {:ok, task} <-
           HTTP.get(url,
             provider: provider,
             receive_timeout: opts[:receive_timeout],
             retry: false
           ) do
      task_status(task)
    end
  end

  def status(_task_id, _opts), do: {:error, :invalid_provider_task_id}

  defp task_status(%{"status" => status} = task) when is_binary(status) do
    case String.downcase(status) do
      "succeeded" ->
        case task["content"] do
          %{"video_url" => url} when is_binary(url) and url != "" ->
            {:succeeded,
             %{
               url: url,
               mime_type: "video/mp4",
               resolution: task["resolution"],
               ratio: task["ratio"],
               duration: task["duration"],
               seed: task["seed"],
               usage: task["usage"]
             }}

          _ ->
            {:error, :missing_video_url}
        end

      status when status in ["failed", "expired", "cancelled"] ->
        message =
          case task["error"] do
            %{"message" => message} -> message
            _ -> nil
          end

        {:failed, {:provider, message || status}}

      _ ->
        :pending
    end
  end

  defp task_status(other), do: {:error, {:bad_response, other}}

  @doc "Streams a completed job's video URL. See `SalixMedia.HTTP.download_stream/2`."
  @spec download_stream(String.t(), keyword()) :: Enumerable.t()
  defdelegate download_stream(url, opts), to: HTTP

  defp async_provider(provider) do
    case normalize_provider(provider.provider) do
      "seedance" ->
        :ok

      _ when provider.credential_scope == "tenant" ->
        {:error, :unsupported_private_media_provider}

      _ ->
        {:error, :unsupported_async_video_provider}
    end
  end

  defp tasks_url(provider) do
    String.trim_trailing(provider.base_url, "/") <> "/contents/generations/tasks"
  end

  defp seedance(prompt, opts) do
    with {:ok, %{provider_task_id: task_id}} <- submit(prompt, opts),
         deadline = SystemsClock.monotonic_time(:millisecond) + poll_deadline_ms(),
         {:ok, task} <- poll_seedance(task_id, opts, deadline),
         {:ok, bytes, mime} <- HTTP.download(task.url) do
      {:ok,
       task
       |> Map.delete(:url)
       |> Map.merge(%{
         bytes: bytes,
         mime_type: if(mime == "", do: task.mime_type, else: mime),
         task_id: task_id
       })}
    end
  end

  defp poll_seedance(task_id, opts, deadline) do
    case status(task_id, opts) do
      {:succeeded, task} ->
        {:ok, task}

      {:failed, reason} ->
        {:error, reason}

      {:error, _} = error ->
        error

      :pending ->
        if SystemsClock.monotonic_time(:millisecond) >= deadline do
          {:error, {:timeout, task_id}}
        else
          SystemsClock.sleep(poll_interval_ms())
          poll_seedance(task_id, opts, deadline)
        end
    end
  end

  defp seedance_content(prompt, inputs) do
    text =
      if String.trim(to_string(prompt)) == "" do
        []
      else
        [%{"type" => "text", "text" => prompt}]
      end

    images =
      inputs
      |> Enum.with_index()
      |> Enum.map(fn {img, idx} ->
        role =
          case {length(inputs), idx} do
            {2, 0} -> "first_frame"
            {2, 1} -> "last_frame"
            _ -> nil
          end

        %{
          "type" => "image_url",
          "image_url" => %{"url" => data_url(img)}
        }
        |> put_if("role", role)
      end)

    text ++ images
  end

  defp data_url(img) do
    mime = img[:mime_type] || img["mime_type"] || "image/png"
    data = img[:data] || img["data"] || ""
    "data:" <> mime <> ";base64," <> Base.encode64(data)
  end

  defp parse_legacy(%{"video" => %{"url" => url}}) when is_binary(url), do: {:ok, %{url: url}}

  defp parse_legacy(%{"video" => %{"b64_json" => b64}}) when is_binary(b64),
    do: {:ok, %{b64: b64, mime_type: "video/mp4"}}

  defp parse_legacy(other), do: {:error, {:bad_response, other}}

  defp normalize_provider(provider) do
    case provider |> to_string() |> String.downcase() |> String.trim() do
      p when p in ["seedance", "seedance2", "seedance-2", "doubao", "volcengine", "ark"] ->
        "seedance"

      _ ->
        ""
    end
  end

  def poll_interval_ms, do: SystemsRuntime.get_env(:salix_media, :video_poll_interval_ms, 5_000)

  defp poll_deadline_ms,
    do: SystemsRuntime.get_env(:salix_media, :video_poll_deadline_ms, 900_000)

  defp put_if(map, _k, nil), do: map
  defp put_if(map, _k, ""), do: map
  defp put_if(map, k, v), do: Map.put(map, k, v)
end
