defmodule SalixIM.Provider.Voice do
  @moduledoc """
  Router operations on a live voice call (`voice.say`, `voice.note`,
  `voice.hang_up`). Contract: `docs/messaging-voice.md`.

  The call is owned by one CallActor in `salix_voice`. This module finds it
  through the `:pg` group `{:call, call_id}` in the `SalixVoice.PG` scope and
  sends it one `{:voice_provider, op, request}` call. `salix_im` does not
  depend on `salix_voice`: the scope is only an atom here, and a node that
  does not run the voice application answers `voice_call_ended`.

  `voice.say` and `voice.note` may name the Worker Task doing the work
  (`task_id`, `task_title`, at most 256 bytes each); the call shows it to the
  caller's client with the request's progress. A delegation taken from the
  current voice source, not given, is marked `delegation_implicit`: the call
  then matches a known Task to its own request first.

  `voice.present_file` shows a local file on the caller's own desktop client,
  for an authenticated Comma app caller (`SalixStore.VoiceDevicePolicy`) only.

  The CallActor checks that the request's Group and connect equal its own. A
  missing or dead call process is `voice_call_ended`; the tool never retries.
  """

  alias SalixIM.Provider.Util

  @pg_scope SalixVoice.PG
  @call_timeout_ms 5_000
  @max_text_bytes 16_000
  @max_task_field_bytes 256
  @max_path_bytes 4_096
  @max_label_bytes 160
  @device_id_regex ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @ops %{
    "voice.say" => :say,
    "voice.note" => :note,
    "voice.hang_up" => :hang_up,
    "voice.present_file" => :present_file
  }

  @doc "The `:pg` scope that holds CallActor groups."
  def pg_scope, do: @pg_scope

  @doc """
  Internal direct push from a silent Quick CUA Task (`SalixIM.QuickCuaTask`) to a live
  `CallActor`, bypassing Router tool context. Supports `:note`, `:complete`, `:fail`, and
  `:cancelled`. Uses non-blocking `SystemsRuntime.Server.cast/2` (`{:voice_provider_notify, ...}`)
  so `ConversationActor` never blocks on `CallActor` and BEAM guarantees strict FIFO ordering
  between the Task and the call. Missing calls or invalid parameters silently return `:ok`.
  """
  @spec notify_call(
          String.t(),
          String.t(),
          String.t(),
          :note | :complete | :fail | :cancelled,
          map()
        ) :: :ok
  def notify_call(call_id, connect_id, group_id, op, params \\ %{})

  def notify_call(call_id, connect_id, group_id, op, params)
      when is_binary(call_id) and call_id != "" and is_binary(connect_id) and connect_id != "" and
             is_binary(group_id) and group_id != "" and
             op in [:note, :complete, :fail, :cancelled] and is_map(params) do
    with {:ok, pid} <- call_pid(call_id),
         {:ok, text} <- text(op, params["text"]),
         {:ok, task} <- task(op, params) do
      delegation_id =
        case param(params, "delegation_id") do
          "" -> nil
          id -> id
        end

      request =
        task
        |> Map.merge(%{
          "group_id" => group_id,
          "connect_id" => connect_id,
          "delegation_id" => delegation_id,
          "text" => text
        })

      request =
        case params["turn_seq"] do
          n when is_integer(n) and n > 0 -> Map.put(request, "turn_seq", n)
          _ -> request
        end

      :ok = SystemsRuntime.Server.cast(pid, {:voice_provider_notify, op, request})
      :ok
    else
      _ -> :ok
    end
  end

  def notify_call(_call_id, _connect_id, _group_id, _op, _params), do: :ok

  def call(agent_id, connect, "voice.present_file", params) when is_map(connect) do
    params = if is_map(params), do: params, else: %{}

    with :ok <- Util.ensure_connected(connect),
         {:ok, user_id, call_id} <- present_file_authority(agent_id, connect, params),
         {:ok, file} <- file_params(params) do
      request =
        Map.merge(file, %{
          "group_id" => connect["group_id"],
          "connect_id" => connect["connect_id"],
          "agent_id" => agent_id,
          "caller_user_id" => user_id
        })

      dispatch(call_id, :present_file, request)
    end
  end

  def call(agent_id, connect, api, params) when is_map(connect) do
    params = if is_map(params), do: params, else: %{}

    with {:ok, op} <- operation(api),
         :ok <- Util.ensure_connected(connect),
         {:ok, text} <- text(op, params["text"]),
         {:ok, task} <- task(op, params),
         {:ok, call_id} <- call_id(params) do
      {delegation_id, implicit?} =
        if op == :hang_up, do: {nil, false}, else: delegation_id(params, call_id)

      request =
        task
        |> Map.merge(%{
          "group_id" => connect["group_id"],
          "connect_id" => connect["connect_id"],
          "agent_id" => agent_id,
          "delegation_id" => delegation_id,
          "text" => text
        })
        |> then(&if(implicit?, do: Map.put(&1, "delegation_implicit", true), else: &1))

      dispatch(call_id, op, request)
    end
  end

  defp present_file_authority(agent_id, connect, params) do
    case SalixIM.QuickCuaTask.authorize_present_file_for_agent(
           connect["group_id"],
           agent_id,
           SalixIM.Provider.current_tool_context(),
           connect["connect_id"],
           params
         ) do
      {:ok, %{caller_user_id: user_id, call_id: cid}} ->
        {:ok, user_id, cid}

      :error ->
        case SalixIM.GroupDirectory.get_agent(agent_id) do
          {:ok, %{"role" => "worker"}} ->
            {:error, SalixStore.VoiceDevicePolicy.denied_message()}

          _ ->
            with {:ok, user_id} <- caller_user_id(),
                 {:ok, cid} <- call_id(params) do
              {:ok, user_id, cid}
            end
        end
    end
  end

  defp caller_user_id do
    case SalixStore.VoiceDevicePolicy.authorize_origins(SalixIM.Provider.current_tool_context()) do
      {:ok, user_id} when is_binary(user_id) and user_id != "" -> {:ok, user_id}
      _ -> {:error, SalixStore.VoiceDevicePolicy.denied_message()}
    end
  end

  defp file_params(params) do
    with device_id when is_binary(device_id) <- params["device_id"],
         true <- Regex.match?(@device_id_regex, device_id) do
      with {:ok, path} <- file_text(params["path"], @max_path_bytes, "path"),
           true <-
             String.starts_with?(path, ["/", "~/"]) or {:error, "path must start with / or ~/"},
           {:ok, label} <- file_text(params["label"], @max_label_bytes, "label") do
        {:ok, %{"device_id" => device_id, "path" => path, "label" => if(label != "", do: label)}}
      end
    else
      _ -> {:error, "device_id must match [A-Za-z0-9._:-]{1,128}"}
    end
  end

  defp file_text(value, max, key) when is_binary(value) do
    if byte_size(value) <= max and String.valid?(value) and not (value =~ ~r/[[:cntrl:]]/u),
      do: {:ok, value},
      else:
        {:error, "#{key} must be valid UTF-8 of at most #{max} bytes without control characters"}
  end

  defp file_text(nil, _max, "label"), do: {:ok, ""}
  defp file_text(_value, _max, key), do: {:error, "#{key} must be a string"}

  defp operation(api) do
    case Map.fetch(@ops, api) do
      {:ok, op} -> {:ok, op}
      :error -> {:error, "Unsupported voice operation"}
    end
  end

  defp text(:cancelled, _text), do: {:ok, nil}
  defp text(:hang_up, nil), do: {:ok, nil}

  defp text(:hang_up, text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:ok, nil}
      text -> bounded_text(text)
    end
  end

  defp text(_op, text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, "text is required"}
      text -> bounded_text(text)
    end
  end

  defp text(:hang_up, _text), do: {:error, "text must be a string"}
  defp text(_op, _text), do: {:error, "text is required"}

  defp task(op, params) when op in [:say, :note, :complete, :fail, :cancelled] do
    Enum.reduce_while(["task_id", "task_title"], {:ok, %{}}, fn key, {:ok, acc} ->
      case params[key] do
        nil ->
          {:cont, {:ok, acc}}

        value when is_binary(value) ->
          value = String.trim(value)

          cond do
            value == "" ->
              {:cont, {:ok, acc}}

            byte_size(value) <= @max_task_field_bytes and String.valid?(value) ->
              {:cont, {:ok, Map.put(acc, key, value)}}

            true ->
              {:halt,
               {:error, "#{key} must be valid UTF-8 of at most #{@max_task_field_bytes} bytes"}}
          end

        _ ->
          {:halt, {:error, "#{key} must be a string"}}
      end
    end)
  end

  defp task(_op, _params), do: {:ok, %{}}

  defp bounded_text(text) do
    if byte_size(text) <= @max_text_bytes and String.valid?(text),
      do: {:ok, text},
      else: {:error, "text must be valid UTF-8 of at most #{@max_text_bytes} bytes"}
  end

  # The trusted origin is the source this Router round answers. Its chat_id
  # is the call and its message_id the delegation (the delegation bridge sets
  # both). Only a voice origin supplies defaults.
  defp call_id(params) do
    case param(params, "call_id") do
      "" ->
        case origin_context()["chat_id"] do
          id when is_binary(id) and id != "" -> {:ok, id}
          _ -> {:error, "call_id is required outside a voice call source"}
        end

      id ->
        {:ok, id}
    end
  end

  # `{delegation_id, implicit?}`: an explicit id, or the current voice
  # source's request (implicit: a named Task's own request wins over it).
  defp delegation_id(params, call_id) do
    case param(params, "delegation_id") do
      "" ->
        context = origin_context()

        if context["chat_id"] == call_id and is_binary(context["message_id"]) and
             context["message_id"] != "",
           do: {context["message_id"], true},
           else: {nil, false}

      id ->
        {id, false}
    end
  end

  defp origin_context do
    case SalixIM.Provider.reply_origin() do
      %{"provider" => "voice", "provider_context" => context} when is_map(context) -> context
      _ -> %{}
    end
  end

  defp dispatch(call_id, op, request) do
    case call_pid(call_id) do
      {:ok, pid} ->
        try do
          pid
          |> SystemsRuntime.Server.call({:voice_provider, op, request}, @call_timeout_ms)
          |> result(call_id)
        catch
          :exit, {:timeout, _} ->
            {:error,
             %{
               "error_class" => "voice_outcome_unknown",
               "message" =>
                 "voice call did not answer in time; the outcome is unknown. Do not repeat the text."
             }}

          :exit, _reason ->
            call_ended()
        end

      :none ->
        call_ended()
    end
  end

  # Hangup is public call state, not a private diagnostic to repair. Keep
  # this terminal outcome visible after another tool succeeds, so the Router
  # does not retry delivery or wait for an ended call to resume.
  defp call_ended do
    {:error,
     %{
       "error_class" => "voice_call_ended",
       "message" => "voice_call_ended",
       "public_summary" =>
         "The voice call has ended. The caller cannot hear further replies. Do not retry voice delivery or wait for this call to resume."
     }}
  end

  @doc false
  def call_pid(call_id) when is_binary(call_id) and call_id != "" do
    case :pg.get_members(@pg_scope, {:call, call_id}) do
      [pid | _] -> {:ok, pid}
      [] -> :none
    end
  rescue
    # The scope's ETS table does not exist: the voice application is not
    # running on this node, so no call can be live here.
    ArgumentError -> :none
  end

  def call_pid(_call_id), do: :none

  defp result({:ok, reply}, call_id) when is_map(reply),
    do: {:ok, Map.put(reply, "call_id", call_id)}

  defp result({:error, :voice_call_ended}, _call_id), do: call_ended()
  defp result({:error, :not_found}, _call_id), do: {:error, "voice delegation not found"}

  defp result({:error, :voice_device_access_denied}, _call_id),
    do: {:error, SalixStore.VoiceDevicePolicy.denied_message()}

  defp result({:error, :forbidden}, _call_id),
    do: {:error, "this voice call belongs to another connect"}

  defp result({:error, {:bad_request, message}}, _call_id) when is_binary(message),
    do: {:error, message}

  defp result(_other, _call_id), do: {:error, "voice call rejected the request"}

  defp param(params, key) do
    case params[key] do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end
end
