defmodule SalixAgent.Tools.TaskCreate do
  @moduledoc """
  A Router shows an interactive New task parameter card in the Comma chat
  (for example when the user tags `/new-task` with their task instructions).
  The card lets the user pick where the Task runs (or who receives it), its
  kind (New task, New request, or Task together), and its model, then creates
  it directly and settles this request so the Router resumes without creating
  a duplicate.
  """

  alias SalixAgent.{CapabilityRequestStore, Waits}
  alias SalixAgent.Tools.AsyncPolicy

  @user_interaction_auto_wait_seconds AsyncPolicy.user_interaction_tool_auto_wait_seconds()
  @request_seconds 600

  def defs do
    [
      {"task.request_create",
       "Show an interactive New task card in this Comma chat so the user can choose where the Task runs (or its recipient), " <>
         "its kind (New task, New request, or Task together), and its model before creating it. " <>
         "Use when the user tags /new-task or explicitly asks to pick Task parameters before starting. " <>
         "Pass prompt with the user's task instructions (without the /new-task tag) and an optional short title. " <>
         "The card creates the Task directly and this call returns status created (or declined / expired). " <>
         "When status is created, confirm briefly and do not create a duplicate Task.", schema(),
       &__MODULE__.request_create/2, @user_interaction_auto_wait_seconds,
       [safety: "write", roles: ["router"], runtimes: [:internal]]}
    ]
  end

  def schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["prompt"],
      "properties" => %{
        "prompt" => %{"type" => "string", "minLength" => 1, "maxLength" => 16_000},
        "title" => %{"type" => "string", "maxLength" => 200}
      }
    }
  end

  def request_create(args, ctx) do
    with :ok <- SalixAgent.Tools.validate_schema(args, schema()),
         prompt when prompt != "" <- String.trim(args["prompt"] || "") do
      title =
        case args["title"] do
          value when is_binary(value) ->
            case String.trim(value) do
              "" -> nil
              trimmed -> trimmed
            end

          _ ->
            nil
        end

      case SalixAgent.Tools.OAuth.conversation_surface(ctx) do
        %{} = surface ->
          create_request(prompt, title, surface, ctx)

        nil ->
          failure(
            "not_in_comma_chat",
            "The New task card shows only in a Comma chat. Ask the user for the target and model or create the Task directly."
          )
      end
    else
      "" ->
        failure("invalid_arguments", "prompt must not be blank")

      {:error, reason} when is_binary(reason) ->
        failure("invalid_arguments", reason)
    end
  end

  defp create_request(prompt, title, surface, ctx) do
    {:ok, %{tenant: tenant, group_id: group_id}} =
      SalixAgent.OAuthStore.agent_oauth_context(ctx.agent_id)

    session_id = ctx.session_id
    tool_call_id = ctx[:tool_call_id] || random_id()

    task_payload =
      %{"prompt" => prompt, "tool_name" => "task.request_create"}
      |> then(fn map -> if title, do: Map.put(map, "title", title), else: map end)

    {:ok, request} =
      CapabilityRequestStore.create_capability_request(
        %{
          "tenant_id" => tenant,
          "group_id" => group_id,
          "source_agent_id" => ctx.agent_id,
          "source_session_id" => session_id,
          "tool_call_id" => tool_call_id,
          "request_type" => "task_create",
          "request_payload" => %{"task_create" => task_payload},
          "expires_at" => div(SystemsClock.system_time(:millisecond), 1000) + @request_seconds
        }
        |> Map.merge(surface)
      )

    content =
      Jason.encode!(%{
        "status" => "running",
        "request_id" => request["request_id"],
        "tool_call_id" => tool_call_id,
        "message" =>
          "The user sees a New task card in this chat to choose the machine or recipient, kind, and model. " <>
            "Wait for them to confirm; this call returns status created once they submit."
      })

    wait =
      Waits.build(
        "new task card",
        @user_interaction_auto_wait_seconds,
        "auto_wait",
        %{"tool_call_id" => tool_call_id, "tool_name" => "task.request_create"}
      )

    {content,
     [
       %{
         "type" => "async_tool_call_started",
         "session_id" => session_id,
         "tool_call_id" => tool_call_id,
         "tool_name" => "task.request_create",
         "input" => Jason.encode!(task_payload),
         "status" => "running",
         "completion_mode" => "external_callback",
         "started_at" => SystemsClock.system_time(:millisecond),
         "auto_wait_seconds" => @user_interaction_auto_wait_seconds
       }
       |> Map.merge(CapabilityRequestStore.execution_fields(request)),
       Waits.event(session_id, wait)
     ]}
  end

  defp random_id, do: SystemsRuntime.Proc.random_bytes(8) |> Base.encode16(case: :lower)

  defp failure(code, message) do
    {:tool_failure, Jason.encode!(%{"code" => code, "message" => message}), code,
     "user_reportable", message, []}
  end
end
