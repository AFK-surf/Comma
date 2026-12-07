defmodule Comma.Analytics.PostHog do
  @moduledoc false

  @max_person_pages 10
  @http_timeout_ms 5_000

  def send_batch(events) do
    config = Comma.Analytics.config()

    ProductAnalytics.PostHog.send_batch(
      events,
      config[:api_key],
      config[:host],
      [:comma_product, :analytics, :batch]
    )
  end

  @doc """
  Deletes every PostHog person matching `distinct_id` along with their events
  (`DELETE /api/projects/:project_id/persons/:id/?delete_events=true`).
  Idempotent: returns `:ok` when no matching person exists or on 404.
  """
  def delete_person(distinct_id) when is_binary(distinct_id) and distinct_id != "" do
    config = Comma.Analytics.config()
    host = String.trim_trailing(to_string(config[:api_host] || config[:host] || ""), "/")
    personal_api_key = config[:personal_api_key]
    project_id = config[:project_id]

    if host != "" and is_binary(personal_api_key) and personal_api_key != "" and
         is_binary(project_id) and project_id != "" do
      encoded_project = URI.encode_www_form(project_id)
      encoded_id = URI.encode_www_form(distinct_id)
      initial_url = "#{host}/api/projects/#{encoded_project}/persons/?distinct_id=#{encoded_id}"

      delete_person_pages(initial_url, host, encoded_project, personal_api_key, 0)
    else
      :ok
    end
  end

  def delete_person(_distinct_id), do: :ok

  defp delete_person_pages(_url, _host, _project, _key, page) when page >= @max_person_pages,
    do: {:error, :posthog_person_page_limit}

  defp delete_person_pages(url, host, encoded_project, key, page) do
    case Req.get(url, req_opts(key)) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        results = parse_results(body)

        with :ok <- delete_person_ids(results, host, encoded_project, key) do
          case next_page_url(body, host) do
            {:ok, next} ->
              delete_person_pages(next, host, encoded_project, key, page + 1)

            :done ->
              :ok

            {:error, reason} ->
              {:error, reason}
          end
        end

      {:ok, %{status: status}} when status == 429 or status >= 500 ->
        {:error, :posthog_unavailable}

      {:ok, %{status: status}} ->
        {:error, {:posthog_rejected, status}}

      {:error, _reason} ->
        {:error, :posthog_unavailable}
    end
  rescue
    _ -> {:error, :posthog_unavailable}
  end

  defp delete_person_ids(results, host, encoded_project, key) do
    Enum.reduce_while(results, :ok, fn
      %{"id" => id}, :ok when is_integer(id) or (is_binary(id) and id != "") ->
        encoded_person_id = URI.encode_www_form(to_string(id))

        url =
          "#{host}/api/projects/#{encoded_project}/persons/#{encoded_person_id}/?delete_events=true"

        case Req.delete(url, req_opts(key)) do
          {:ok, %{status: status}} when status in [200, 202, 204, 404] ->
            {:cont, :ok}

          {:ok, %{status: status}} when status == 429 or status >= 500 ->
            {:halt, {:error, :posthog_unavailable}}

          {:ok, %{status: status}} ->
            {:halt, {:error, {:posthog_rejected, status}}}

          {:error, _reason} ->
            {:halt, {:error, :posthog_unavailable}}
        end

      _other, :ok ->
        {:cont, :ok}
    end)
  end

  defp parse_results(%{"results" => results}) when is_list(results), do: results

  defp parse_results(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"results" => results}} when is_list(results) -> results
      _ -> []
    end
  end

  defp parse_results(_body), do: []

  defp next_page_url(%{"next" => next}, host) when is_binary(next) and next != "",
    do: resolve_next_url(next, host)

  defp next_page_url(body, host) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"next" => next}} when is_binary(next) and next != "" ->
        resolve_next_url(next, host)

      _ ->
        :done
    end
  end

  defp next_page_url(_body, _host), do: :done

  defp resolve_next_url("/" <> _ = path, host), do: {:ok, host <> path}

  defp resolve_next_url(next, host) do
    base = URI.parse(host)
    target = URI.parse(next)

    if target.scheme == base.scheme and target.host == base.host and target.port == base.port do
      {:ok, next}
    else
      {:error, :posthog_invalid_next_url}
    end
  end

  defp req_opts(personal_api_key) do
    [
      headers: [{"authorization", "Bearer " <> personal_api_key}],
      retry: false,
      redirect: false,
      receive_timeout: @http_timeout_ms,
      connect_options: [timeout: @http_timeout_ms]
    ]
  end
end
