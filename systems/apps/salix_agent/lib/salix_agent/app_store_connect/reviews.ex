defmodule SalixAgent.AppStoreConnect.Reviews do
  @moduledoc """
  App Store Connect customer reviews: list, reply, delete reply, and lookup response ID.
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @max_review_response_chars 5_970

  @spec list_reviews(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_reviews(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    limit = HTTP.clamp_int(Keyword.get(opts, :limit), 50, 1, 200)
    territory = Keyword.get(opts, :territory)
    rating = Keyword.get(opts, :rating)

    query =
      [
        {"sort", "-createdDate"},
        {"limit", Integer.to_string(limit)},
        {"include", "response"}
      ]
      |> HTTP.maybe_add_query("filter[territory]", territory)
      |> HTTP.maybe_add_query("filter[rating]", rating && to_string(rating))

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/customerReviews",
             query,
             nil,
             opts
           ) do
      responses = HTTP.index_included(body, "customerReviewResponses")

      reviews =
        body
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}
          resp_id = HTTP.relationship_id(item, "response")
          resp = resp_id && Map.get(responses, resp_id)
          resp_attrs = (resp && Map.get(resp, "attributes")) || %{}

          %{
            "id" => Map.get(item, "id"),
            "rating" => Map.get(attrs, "rating"),
            "title" => Map.get(attrs, "title"),
            "body" => Map.get(attrs, "body"),
            "reviewer_nickname" => Map.get(attrs, "reviewerNickname"),
            "territory" => Map.get(attrs, "territory"),
            "created_date" => Map.get(attrs, "createdDate"),
            "response" =>
              if(is_map(resp),
                do: %{
                  "id" => Map.get(resp, "id"),
                  "response_body" => Map.get(resp_attrs, "responseBody"),
                  "state" => Map.get(resp_attrs, "state"),
                  "last_modified_date" => Map.get(resp_attrs, "lastModifiedDate")
                },
                else: nil
              )
          }
        end)

      {:ok, %{"app_id" => app_id, "count" => length(reviews), "reviews" => reviews}}
    end
  end

  @spec reply_review(map(), String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reply_review(credentials, review_id, response_body, opts \\ [])
      when is_map(credentials) and is_binary(review_id) and is_binary(response_body) and
             is_list(opts) do
    trimmed_body = String.trim(response_body)

    cond do
      HTTP.validate_id(review_id, :invalid_review_id) != :ok ->
        {:error, :invalid_review_id}

      trimmed_body == "" ->
        {:error, :empty_response_body}

      String.length(trimmed_body) > @max_review_response_chars ->
        {:error,
         {:field_too_long, "responseBody", @max_review_response_chars,
          String.length(trimmed_body)}}

      true ->
        payload = %{
          "data" => %{
            "type" => "customerReviewResponses",
            "attributes" => %{"responseBody" => trimmed_body},
            "relationships" => %{
              "review" => %{"data" => %{"type" => "customerReviews", "id" => review_id}}
            }
          }
        }

        with {:ok, body} <-
               HTTP.asc_request(credentials, :post, "/customerReviewResponses", [], payload, opts) do
          data = Map.get(body, "data") || %{}
          attrs = Map.get(data, "attributes") || %{}

          {:ok,
           %{
             "id" => Map.get(data, "id"),
             "review_id" => review_id,
             "response_body" => Map.get(attrs, "responseBody", trimmed_body),
             "state" => Map.get(attrs, "state")
           }}
        end
    end
  end

  @spec delete_review_reply(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def delete_review_reply(credentials, response_id, opts \\ [])
      when is_map(credentials) and is_binary(response_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(response_id, :invalid_response_id),
         {:ok, _resp} <-
           HTTP.asc_request(
             credentials,
             :delete,
             "/customerReviewResponses/#{response_id}",
             [],
             nil,
             opts
           ) do
      {:ok, %{"action" => "delete", "response_id" => response_id, "deleted" => true}}
    end
  end

  @spec get_review_response_id(map(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def get_review_response_id(credentials, review_id, opts \\ [])
      when is_map(credentials) and is_binary(review_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(review_id, :invalid_review_id),
         {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/customerReviews/#{review_id}/response",
             [],
             nil,
             opts
           ) do
      case get_in(resp, ["data", "id"]) do
        id when is_binary(id) and id != "" -> {:ok, id}
        _ -> {:error, :not_found}
      end
    end
  end
end
