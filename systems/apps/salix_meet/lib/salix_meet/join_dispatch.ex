defmodule SalixMeet.JoinDispatch do
  @moduledoc """
  Durable join outbox for one Meeting.

  The winning caller claims the Meeting with CAS, invokes its runtime driver,
  and checkpoints the same generation. Automatic placement records its target
  before dispatch and releases it only after confirmed nonacceptance.

  A retry requires a runtime liveness answer or attested join idempotency.
  A live session converges the outbox without another join. An unknown outcome
  retains the selected target. The runtime owns join idempotency by Meeting ID.
  """

  require Logger

  alias SalixMeet.{RuntimeDriver, RuntimeEvents, Store}

  @compensating_leave_unreachable_grace_s 60

  @spec run(String.t(), keyword()) :: {:ok, integer()} | {:error, term()}
  def run(meeting_id, opts \\ []) when is_binary(meeting_id) do
    generation = random_generation()

    claim = %{
      "generation" => generation,
      "claimed_by" => opts[:claimed_by] || default_claimed_by()
    }

    with {:ok, opts} <- put_retry_liveness(meeting_id, opts) do
      case Store.claim_join_dispatch(meeting_id, claim, opts) do
        {:ok, :claimed, doc, _etag, _dispatch} ->
          dispatch_claimed(meeting_id, generation, doc, opts)

        {:ok, :dispatched, doc, _etag, _dispatch} ->
          {:ok, doc["join_requested_at"]}

        {:error, _} = error ->
          error
      end
    end
  end

  # The probe runs only when the current record is a retry candidate; a fresh
  # first dispatch asks the runtime nothing. The claim CAS re-validates the
  # candidate predicate and refuses a retry re-claim without a definite
  # answer, so a race between this peek and the claim cannot bypass the gate.
  defp put_retry_liveness(meeting_id, opts) do
    case Store.get(meeting_id) do
      {:ok, doc, _etag} ->
        if Store.join_retry_candidate?(doc, opts[:now]) do
          case session_liveness(meeting_id, doc) do
            answer when answer in [:live, :none] ->
              {:ok, Keyword.put(opts, :liveness, answer)}

            :unavailable_idempotent ->
              # The runtime attests idempotent join: the runtime-authority
              # face of contract one is in place, so the retry may dispatch
              # without a definite liveness answer.
              {:ok, Keyword.put(opts, :liveness, :idempotent_join)}

            :unavailable ->
              {:error, :join_liveness_unavailable}
          end
        else
          {:ok, opts}
        end

      {:error, :not_found} ->
        {:ok, opts}

      {:error, _} = error ->
        error
    end
  end

  # A Feishu/Lark meeting has no runtime: the bot is in it when `bots/join`
  # answered, and a refused or unanswered join left it out.
  defp session_liveness(_meeting_id, %{"state" => %{"runtime_source" => "lark_bot"} = state}) do
    if get_in(state, ["lark_bot", "meeting_id"]) in [nil, ""], do: :none, else: :live
  end

  defp session_liveness(meeting_id, doc) do
    if SystemsRuntime.get_env(:salix_meet, :runtime_driver) == SalixMeet.RuntimeDriver.HTTP,
      do: :unavailable,
      else: selected_runtime_liveness(meeting_id, doc)
  end

  defp selected_runtime_liveness(meeting_id, doc) do
    state = doc["state"] || %{}

    case SalixMeet.Ports.MeetingDispatch.session_status(%{
           "meeting_id" => meeting_id,
           "group_id" => state["group_id"],
           "connect_id" => state["connect_id"],
           "tenant_id" => state["tenant_id"],
           "runtime_target" => state["runtime_target"],
           "compute_environment_id" => state["compute_environment_id"],
           "workload_id" => state["workload_id"],
           "attempt" => state["attempt"],
           "runtime_source" => state["runtime_source"]
         }) do
      {:ok, answer} when answer in [:live, :none, :unavailable, :unavailable_idempotent] ->
        answer

      _other ->
        :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  defp dispatch_claimed(meeting_id, generation, doc, opts) do
    if terminal_before_dispatch?(meeting_id, doc) do
      _ =
        Store.checkpoint_join_dispatch(
          meeting_id,
          generation,
          {:abandoned, :terminal_meeting},
          opts
        )

      clear_pending_join_flags(meeting_id)
      {:error, :terminal_meeting}
    else
      outcome = safe_runtime_join(doc)

      case outcome do
        :ok ->
          checkpoint_success(meeting_id, generation, doc, opts)

        {:ok, %{"accepted" => false, "reason_code" => "already_in_meeting"} = rejection} ->
          checkpoint_other(
            meeting_id,
            generation,
            {:abandoned, {:already_in_meeting, rejection["existing_meeting_id"]}},
            opts
          )

        {:ok, _response} ->
          checkpoint_success(meeting_id, generation, doc, opts)

        {:deferred, reason} ->
          checkpoint_other(meeting_id, generation, {:deferred, reason}, opts)

        {:abandoned, reason} ->
          checkpoint_other(meeting_id, generation, {:abandoned, reason}, opts)

        {:error, reason} ->
          checkpoint_failure(meeting_id, generation, reason, opts)
      end
    end
  end

  defp terminal_before_dispatch?(meeting_id, doc) do
    case Store.get(meeting_id) do
      {:ok, %{"state" => state}, _etag} when is_map(state) ->
        state["status"] in RuntimeEvents.terminal_statuses()

      _ ->
        get_in(doc || %{}, ["state", "status"]) in RuntimeEvents.terminal_statuses()
    end
  end

  defp clear_pending_join_flags(meeting_id) do
    _ =
      Store.update_state_retrying(meeting_id, fn current ->
        (current || %{})
        |> Map.delete("pending_immediate_join")
        |> Map.delete("pending_start_notice")
        |> Map.delete("pending_trigger")
        |> Map.delete("pending_triggers")
      end)

    :ok
  end

  defp checkpoint_other(meeting_id, generation, {kind, reason} = outcome, opts) do
    case Store.checkpoint_join_dispatch(meeting_id, generation, outcome, opts) do
      {:ok, _doc, _etag} when kind == :deferred -> {:error, {:join_deferred, reason}}
      {:ok, _doc, _etag} -> {:error, {:join_abandoned, reason}}
      {:error, error} -> {:error, {:join_dispatch_checkpoint_failed, error}}
    end
  end

  defp checkpoint_success(meeting_id, generation, doc, opts) do
    case Store.checkpoint_join_dispatch(meeting_id, generation, :dispatched, opts) do
      {:ok, _completed, _etag} ->
        {:ok, doc["join_requested_at"]}

      {:error, {:terminal_meeting, terminal_doc, comp_token}} ->
        compensate_terminal_join_leave(meeting_id, terminal_doc, comp_token)
        {:error, :terminal_meeting}

      {:error, {:terminal_checkpoint_failed, terminal_doc, reason}} ->
        best_effort_terminal_leave(meeting_id, terminal_doc)
        {:error, {:join_dispatch_checkpoint_failed, reason}}

      {:error, reason} ->
        {:error, {:join_dispatch_checkpoint_failed, reason}}
    end
  end

  @doc false
  @spec compensate_terminal_join_leave(String.t(), map(), term()) :: :ok | {:error, term()}
  def compensate_terminal_join_leave(meeting_id, doc, expected_token \\ nil) do
    with {:ok, state, observed_token, observed_since} <-
           resolve_compensating_leave_state(meeting_id, doc, expected_token) do
      if state["runtime_source"] != "lark_bot" do
        payload = terminal_leave_payload(meeting_id, state)

        case dispatch_terminal_leave(meeting_id, payload) do
          :ok ->
            clear_pending_compensating_leave(meeting_id, observed_token)

          {:error, :runtime_unreachable} ->
            handle_compensating_leave_unreachable(
              meeting_id,
              payload,
              observed_token,
              observed_since
            )

          {:error, _reason} = error ->
            error
        end
      else
        clear_pending_compensating_leave(meeting_id, observed_token)
      end
    end
  end

  defp resolve_compensating_leave_state(meeting_id, doc, nil) do
    case Store.get(meeting_id) do
      {:ok, %{"state" => latest_state}, _etag} when is_map(latest_state) ->
        merged =
          (doc["state"] || %{})
          |> Map.delete("compensating_leave_unreachable_since")
          |> Map.merge(latest_state)

        {:ok, merged, latest_state["pending_compensating_leave"],
         latest_state["compensating_leave_unreachable_since"]}

      {:error, reason} ->
        {:error, reason}

      _other ->
        {:error, :invalid_meeting_state}
    end
  end

  defp resolve_compensating_leave_state(_meeting_id, doc, expected_token) do
    state = (doc || %{})["state"] || %{}
    {:ok, state, expected_token, state["compensating_leave_unreachable_since"]}
  end

  defp best_effort_terminal_leave(meeting_id, doc) do
    state = (doc || %{})["state"] || %{}

    if state["runtime_source"] != "lark_bot" do
      _ = dispatch_terminal_leave(meeting_id, terminal_leave_payload(meeting_id, state))
    end

    :ok
  end

  defp terminal_leave_payload(meeting_id, state) do
    %{
      "meeting_id" => meeting_id,
      "tenant_id" => state["tenant_id"],
      "group_id" => to_string(state["group_id"] || ""),
      "connect_id" => state["connect_id"],
      "runtime_source" => state["runtime_source"],
      "runtime_policy" => state["runtime_policy"],
      "runtime_target" => state["runtime_target"],
      "native_node" => state["native_node"],
      "compute_environment_id" => state["compute_environment_id"],
      "workload_id" => state["workload_id"],
      "attempt" => state["attempt"]
    }
  end

  defp handle_compensating_leave_unreachable(meeting_id, payload, observed_token, observed_since) do
    case probe_terminal_leave_status(payload) do
      {:ok, :none} ->
        clear_pending_compensating_leave(meeting_id, observed_token)

      {:ok, :live} ->
        _ = reset_compensating_leave_unreachable_since(meeting_id, observed_token)
        {:error, :runtime_unreachable}

      _unavailable ->
        grace_s = compensating_leave_unreachable_grace_s()

        case Store.update_state_retrying(meeting_id, fn current ->
               current = current || %{}
               current_token = current["pending_compensating_leave"]
               since = current["compensating_leave_unreachable_since"]
               now = SystemsClock.system_time(:second)
               completed_at = SystemsClock.system_time(:millisecond)

               cond do
                 not compensating_token_matches?(current_token, observed_token) ->
                   current

                 since != observed_since ->
                   current

                 is_integer(since) and now - since >= grace_s ->
                   current
                   |> maybe_delete_compensating_token(observed_token)
                   |> Map.delete("compensating_leave_unreachable_since")
                   |> abandon_dispatching_terminal(completed_at)

                 is_nil(since) ->
                   Map.put(current, "compensating_leave_unreachable_since", now)

                 true ->
                   current
               end
             end) do
          {:ok, %{"state" => updated_state}, _etag} when is_map(updated_state) ->
            cleared? =
              if is_nil(observed_token) do
                is_nil(updated_state["pending_compensating_leave"]) and
                  not is_integer(updated_state["compensating_leave_unreachable_since"]) and
                  get_in(updated_state, ["join_dispatch", "status"]) != "dispatching"
              else
                is_nil(updated_state["pending_compensating_leave"])
              end

            if cleared? do
              if is_integer(observed_since) do
                Logger.warning(
                  "meeting #{meeting_id} compensating leave remained runtime_unreachable for >= #{grace_s}s; cleared pending_compensating_leave"
                )
              end

              :ok
            else
              {:error, :runtime_unreachable}
            end

          {:error, reason} ->
            {:error, reason}

          _other ->
            {:error, :invalid_meeting_state}
        end
    end
  end

  defp probe_terminal_leave_status(payload) do
    SalixMeet.Ports.MeetingDispatch.session_status(Map.put(payload, "timeout_ms", 1_500))
  rescue
    _ -> {:ok, :unavailable}
  catch
    _, _ -> {:ok, :unavailable}
  end

  defp reset_compensating_leave_unreachable_since(meeting_id, observed_token) do
    Store.update_state_retrying(meeting_id, fn current ->
      current = current || %{}

      if compensating_token_matches?(current["pending_compensating_leave"], observed_token) and
           Map.has_key?(current, "compensating_leave_unreachable_since") do
        Map.delete(current, "compensating_leave_unreachable_since")
      else
        current
      end
    end)
  end

  defp maybe_delete_compensating_token(state, nil), do: state

  defp maybe_delete_compensating_token(state, _observed_token),
    do: Map.delete(state, "pending_compensating_leave")

  defp compensating_token_matches?(current_token, nil), do: is_nil(current_token)

  defp compensating_token_matches?(current_token, observed_token),
    do: current_token == observed_token

  defp compensating_leave_unreachable_grace_s do
    case SystemsRuntime.get_env(
           :salix_meet,
           :compensating_leave_unreachable_grace_s,
           @compensating_leave_unreachable_grace_s
         ) do
      n when is_integer(n) and n > 0 -> n
      _ -> @compensating_leave_unreachable_grace_s
    end
  end

  defp dispatch_terminal_leave(meeting_id, payload) do
    case SalixMeet.Ports.MeetingDispatch.leave(payload) do
      :ok ->
        :ok

      {:ok, _} ->
        :ok

      {:error, :not_found} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "meeting #{meeting_id} compensating leave after terminal join dispatch failed: #{inspect(reason)}"
        )

        {:error, reason}
    end
  rescue
    error ->
      Logger.warning(
        "meeting #{meeting_id} compensating leave after terminal join dispatch crashed: #{Exception.message(error)}"
      )

      {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason ->
      Logger.warning(
        "meeting #{meeting_id} compensating leave after terminal join dispatch exited: #{inspect({kind, reason})}"
      )

      {:error, {kind, reason}}
  end

  defp clear_pending_compensating_leave(meeting_id, observed_token) do
    completed_at = SystemsClock.system_time(:millisecond)

    case Store.update_state_retrying(meeting_id, fn current ->
           current = current || %{}
           current_token = current["pending_compensating_leave"]

           cond do
             is_nil(observed_token) ->
               if is_nil(current_token) do
                 current
                 |> Map.delete("compensating_leave_unreachable_since")
                 |> abandon_dispatching_terminal(completed_at)
               else
                 current
               end

             current_token == observed_token ->
               current
               |> Map.delete("pending_compensating_leave")
               |> Map.delete("compensating_leave_unreachable_since")
               |> abandon_dispatching_terminal(completed_at)

             true ->
               current
           end
         end) do
      {:ok, _doc, _etag} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp abandon_dispatching_terminal(state, completed_at) do
    dispatch = state["join_dispatch"] || %{}

    if state["status"] in RuntimeEvents.terminal_statuses() and
         dispatch["status"] == "dispatching" do
      abandoned =
        dispatch
        |> Map.put("status", "abandoned")
        |> Map.put("completed_at", completed_at)
        |> Map.put("last_error", ":terminal_meeting")

      Map.put(state, "join_dispatch", abandoned)
    else
      state
    end
  end

  defp checkpoint_failure(meeting_id, generation, reason, opts) do
    case Store.checkpoint_join_dispatch(meeting_id, generation, {:failed, reason}, opts) do
      {:ok, _failed, _etag} -> {:error, {:join_failed, inspect(reason)}}
      {:error, error} -> {:error, {:join_dispatch_checkpoint_failed, error}}
    end
  end

  # The platform holds a Feishu/Lark meeting's bot: no runtime is dispatched.
  defp safe_runtime_join(%{"state" => %{"runtime_source" => "lark_bot"}} = doc) do
    SalixMeet.LarkBot.join_scheduled(doc)
  rescue
    error -> {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp safe_runtime_join(doc) do
    RuntimeDriver.join(doc)
  rescue
    error -> {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp random_generation do
    18 |> SystemsRuntime.Proc.random_bytes() |> Base.url_encode64(padding: false)
  end

  defp default_claimed_by do
    "#{node()}:#{inspect(SystemsRuntime.Proc.self())}"
  end
end
