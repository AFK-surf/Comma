defmodule SalixMeet.Release do
  @moduledoc """
  Online release backfill for the PostgreSQL meeting group projection.

  The projection-first writer shipped in PR #934 and reached the fleet before
  the later `salix-20260831000101` online migration began invoking this
  entrypoint. Both the previous and candidate runtime therefore write the
  PostgreSQL row before creating authoritative S3 state, so an idempotent online
  pass can fill legacy rows and seal readiness without stopping serving traffic.

  Runtime and operator audits are read-only. They can detect drift after the
  marker is sealed. A later online release pass can repair missing rows; it
  never deletes extra rows while projection-first writers are live.
  """

  alias SalixMeet.Store
  alias SalixStore.{MeetingGroupProjectionReadiness, MeetingGroupProjections}

  @doc "Online release entrypoint; call only after the projection-first writer has reached every environment."
  @spec run_online_group_projection_backfill() :: :ok | {:error, term()}
  def run_online_group_projection_backfill do
    with {:ok, meeting_ids} <- Store.list(),
         {:ok, plan} <- projection_plan(meeting_ids),
         :ok <- project_rows(Enum.reverse(plan.rows)),
         {:ok, projected_count} <- verify_all(meeting_ids),
         :ok <- verify_projection_count(projected_count),
         :ok <- MeetingGroupProjections.mark_ready(plan.counts),
         :ok <- MeetingGroupProjectionReadiness.refresh() do
      :ok
    end
  end

  @doc "Read-only exact audit of every authoritative meeting after readiness is sealed."
  @spec audit_group_projection() :: :ok | {:error, term()}
  def audit_group_projection do
    with :ok <- require_sealed_marker(),
         {:ok, meeting_ids} <- Store.list(),
         {:ok, projected_count} <- verify_all(meeting_ids),
         :ok <- verify_projection_count(projected_count) do
      :ok
    end
  end

  @doc """
  Read-only bounded audit page used by the periodic drift detector.

  Pages are read minutes apart while writers stay live. Each page therefore
  compares its own S3 key range with the projection rows in that same range,
  counted right after the LIST. A meeting created later in an already audited
  range is not drift. `after_meeting_id` is the last meeting id that the
  previous page returned; omit it on the first page.
  """
  @spec audit_group_projection_page(keyword()) ::
          {:ok, %{continuation_token: String.t() | nil, after_meeting_id: String.t() | nil}}
          | {:error, term()}
  def audit_group_projection_page(opts \\ [])

  def audit_group_projection_page(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      after_id = Keyword.get(opts, :after_meeting_id)
      list_opts = Keyword.take(opts, [:page_size, :continuation_token])

      with true <- is_nil(after_id) or (is_binary(after_id) and after_id != ""),
           true <-
             Keyword.keys(opts) -- [:page_size, :continuation_token, :after_meeting_id] == [],
           :ok <- require_sealed_marker(),
           {:ok, page} <- Store.list_page(list_opts),
           last_id = List.last(page.meeting_ids) || after_id,
           {:ok, row_count} <- page_range_row_count(page, after_id, last_id),
           {:ok, page_count} <- verify_all(page.meeting_ids),
           :ok <- compare_projection_count(page_count, row_count) do
        {:ok, %{continuation_token: page.continuation_token, after_meeting_id: last_id}}
      else
        false -> {:error, :invalid}
        {:error, _reason} = error -> error
      end
    else
      {:error, :invalid}
    end
  end

  def audit_group_projection_page(_opts), do: {:error, :invalid}

  defp projection_plan(meeting_ids) do
    Enum.reduce_while(
      meeting_ids,
      {:ok,
       %{
         rows: [],
         counts: %{
           "meeting_state_count" => 0,
           "projected_meeting_count" => 0,
           "unscoped_meeting_count" => 0
         }
       }},
      fn meeting_id, {:ok, plan} ->
        case Store.get(meeting_id) do
          {:ok, %{"state" => %{"group_id" => group_id}}, _etag}
          when is_binary(group_id) and group_id != "" ->
            {:cont,
             {:ok,
              %{
                rows: [{meeting_id, group_id} | plan.rows],
                counts:
                  plan.counts
                  |> Map.update!("meeting_state_count", &(&1 + 1))
                  |> Map.update!("projected_meeting_count", &(&1 + 1))
              }}}

          {:ok, %{"state" => state}, _etag} when is_map(state) ->
            {:cont,
             {:ok,
              %{
                plan
                | counts:
                    plan.counts
                    |> Map.update!("meeting_state_count", &(&1 + 1))
                    |> Map.update!("unscoped_meeting_count", &(&1 + 1))
              }}}

          other ->
            {:halt, {:error, {:state_unreadable, meeting_id, other}}}
        end
      end
    )
  end

  defp project_rows(rows) do
    Enum.reduce_while(rows, :ok, fn {meeting_id, group_id}, :ok ->
      case MeetingGroupProjections.ensure(group_id, meeting_id) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:projection_write_failed, meeting_id, reason}}}
      end
    end)
  end

  defp verify_all(meeting_ids) do
    Enum.reduce_while(meeting_ids, {:ok, 0}, fn meeting_id, {:ok, projected_count} ->
      case Store.get(meeting_id) do
        {:ok, %{"state" => %{"group_id" => group_id}}, _etag}
        when is_binary(group_id) and group_id != "" ->
          case MeetingGroupProjections.fetch_group(meeting_id) do
            {:ok, ^group_id} -> {:cont, {:ok, projected_count + 1}}
            other -> {:halt, {:error, {:projection_mismatch, meeting_id, other}}}
          end

        {:ok, %{"state" => state}, _etag} when is_map(state) ->
          {:cont, {:ok, projected_count}}

        other ->
          {:halt, {:error, {:state_unreadable, meeting_id, other}}}
      end
    end)
  end

  # The last page owns every key after the previous page. A middle page with
  # no meeting state key owns no range of its own. The rows are counted before
  # the state reads so a meeting created meanwhile cannot enter the range.
  defp page_range_row_count(%{continuation_token: nil}, after_id, _last_id),
    do: range_row_count(after_id, nil)

  defp page_range_row_count(%{meeting_ids: []}, _after_id, _last_id), do: {:ok, 0}

  defp page_range_row_count(_page, after_id, last_id), do: range_row_count(after_id, last_id)

  defp range_row_count(after_id, through_id) do
    case MeetingGroupProjections.count_state_key_range(after_id, through_id) do
      {:ok, count} -> {:ok, count}
      {:error, reason} -> {:error, {:projection_count_unavailable, reason}}
    end
  end

  defp compare_projection_count(expected_count, expected_count), do: :ok

  defp compare_projection_count(expected_count, actual_count),
    do: {:error, {:projection_count_mismatch, expected_count, actual_count}}

  defp verify_projection_count(expected_count) do
    case MeetingGroupProjections.count() do
      {:ok, ^expected_count} -> :ok
      {:ok, actual_count} -> {:error, {:projection_count_mismatch, expected_count, actual_count}}
      {:error, reason} -> {:error, {:projection_count_unavailable, reason}}
    end
  end

  defp require_sealed_marker do
    case MeetingGroupProjections.marker_status() do
      :present -> :ok
      :absent -> {:error, :meeting_source_unsealed}
      {:error, reason} -> {:error, {:marker_unreadable, reason}}
    end
  end
end
